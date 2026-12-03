<#
Written by Harry Shelton
Script Name: Backup-CloudflareDNS.ps1
Version: 2.2.1
Integrated DNS Drift Detection with aggregated HTML Email alerting (via a Logic App) for the Service Desk.
Added Cloudflare API pagination handling to support enterprise tenants with 50+ domains.
A failed run now ends the job as "Failed". One failing domain no longer stops the customer's other domains,
Cloudflare API calls are retried, and a failed download of the previous backup is no longer read as a first backup.
#>

Import-Module Az.Accounts -ErrorAction Stop
try {
    Connect-AzAccount -Identity -ErrorAction Stop | Out-Null
    $ctx = Get-AzContext
    Write-Output "Connected to Azure. Account: $($ctx.Account.Id) | Subscription: $($ctx.Subscription.Name)"
}
catch {
    throw "Managed Identity login failed: $($_.Exception.Message)"
}
# =========================================================================
# =========================================================================
# #### Environment Variables - Update These ####

#Key Vault that holds the Cloudflare API Key and Email Webhook URL secrets.
$VaultName = "yourmsp-cf-kv-01"
#Global Secret Name for the Cloudflare API Key stored in the Key Vault.
$GlobalSecretName = "CLOUDFLARE-API-KEY"
#Global Secret Name for the Email Webhook URL stored in the Key Vault.
$EmailSecretName = "EMAIL-WEBHOOK-URL"
#Storage Account that holds the DNS backups for all customers. This is a single storage account for all customers, not per-customer.
$BackupStorageAccountName = "yourmspdnsbackups"
#Storage Account that holds the Azure Table with the list of customers to backup. This is a single storage account for all customers, not per-customer.
$TableStorageAccountName = "yourmspcustomerlist"
#Table Name within the above storage account that holds the list of customers to backup. Each row must have a RowKey (Customer Name) and AccountId (Cloudflare Account ID).
$TableName = "ProtectedCustomers"
#Storage Container Name within the above storage account that holds the DNS backups for all customers. This is a single container for all customers, not per-customer.
$ContainerName = "dns-backups"
# Resource group that holds the BACKUP storage account ($BackupStorageAccountName).
$BackupResourceGroupName = "rg-cloudflarebackup-ukwest-01"
# ------------------------------
# =========================================================================
# =========================================================================

#No requirement to update anything below me:

#Get the dynamic IP of the Azure Automation Worker.
Write-Output "Discovering local worker IP..."
$WorkerIP = (Invoke-RestMethod -Uri "https://ifconfig.me/ip").Trim()
Write-Output "Worker IP is $WorkerIP. Whitelisting on firewalls..."

# =========================================================================
# Main Block - for firewall updating and backups
# =========================================================================
try {
    #Update the Firewalls (Key Vault and Backup Storage ONLY)
    Write-Output "Attempting to add IP to Key Vault firewall..."
    Add-AzKeyVaultNetworkRule -VaultName $VaultName -IpAddressRange "$WorkerIP/32" -ErrorAction Stop
    
    Write-Output "Attempting to add IP to Backup Storage Account firewall..."
    Add-AzStorageAccountNetworkRule -ResourceGroupName $BackupResourceGroupName -Name $BackupStorageAccountName -IPAddressOrRange $WorkerIP -ErrorAction Stop

    #Query the Config Table
    Write-Output "Querying Azure Table '$TableName' from Customer List Storage..."
    # Az.Accounts 5.0.0+ (Az 14.0.0+) returns the token as a SecureString by default.
    # -AsSecureString + ConvertFrom-SecureString -AsPlainText works on both old and new Az.
    $StorageToken = Get-AzAccessToken -ResourceUrl "https://storage.azure.com/" -AsSecureString |
        Select-Object -ExpandProperty Token |
        ConvertFrom-SecureString -AsPlainText
    $TableApiUrl = "https://$TableStorageAccountName.table.core.windows.net/$TableName`()"
    $TableHeaders = @{
        "Authorization" = "Bearer $StorageToken"
        "x-ms-version"  = "2019-02-02"
        "Accept"        = "application/json;odata=nometadata"
    }
    
    $TableResponse = Invoke-RestMethod -Uri $TableApiUrl -Method Get -Headers $TableHeaders -ErrorAction Stop
    $ClientConfigurations = $TableResponse.value

    if (-not $ClientConfigurations) {
        Write-Warning "No customers found in the '$TableName' table. Exiting."
        exit
    }

    #Retry Loop
    Write-Output "Waiting for Key Vault and Backup Storage firewalls to propagate..."
    $StorageContext = New-AzStorageContext -StorageAccountName $BackupStorageAccountName -UseConnectedAccount
    
    $MaxRetries = 6
    $RetryWaitSeconds = 30
    $FirewallsOpen = $false
    $Attempt = 0

    while (-not $FirewallsOpen -and $Attempt -lt $MaxRetries) {
        $Attempt++
        Start-Sleep -Seconds $RetryWaitSeconds
        
        try {
            Write-Output "Attempt $Attempt to verify firewalls..."
            
            #Can we read the Key Vault Secrets?
            $TokenSecret = Get-AzKeyVaultSecret -VaultName $VaultName -Name $GlobalSecretName -AsPlainText -ErrorAction Stop
            $EmailWebhookUrl = Get-AzKeyVaultSecret -VaultName $VaultName -Name $EmailSecretName -AsPlainText -ErrorAction Stop
            
            #Can we read the Backup Blob Container?
            Get-AzStorageContainer -Context $StorageContext -Name $ContainerName -ErrorAction Stop | Out-Null
            
            $FirewallsOpen = $true
            Write-Output "Firewalls are open! Proceeding with Cloudflare backups."
        }
        catch {
            #If we get a 403 Forbidden or AuthorizationFailure, keep waiting.
            if ($_.Exception.Message -match "403" -or $_.Exception.Message -match "Forbidden" -or $_.Exception.Message -match "AuthorizationFailure") {
                Write-Output "Firewalls still propagating. Retrying in $RetryWaitSeconds seconds..."
            }
            else {
                throw "Unexpected error during firewall verification: $_"
            }
        }
    }

    if (-not $FirewallsOpen) {
        throw "Azure firewalls failed to open after 3 minutes. Aborting backup run."
    }

    #Prepare Cloudflare Auth Headers
    $Headers = @{
        "Authorization" = "Bearer $TokenSecret"
        "Content-Type"  = "application/json"
    }

    # =========================================================================
    # CLOUDFLARE BACKUP SECTION WITH DRIFT DETECTION & ALERTING - LOOPS PER CUSTOMER FOR ALERT EMAILS
    # =========================================================================
    
    #Cloudflare API calls are retried on a failed response (rate limit or server error) before the domain is given up on
    $ApiRetryCount = 3
    $ApiRetryWaitSeconds = 5
    $FailedCustomers = @() #Customers with at least one domain, or the whole account, not backed up

    # Loop through each customer account
    foreach ($Client in $ClientConfigurations) {
        $CustomerName = $Client.RowKey
        $AccountId = $Client.AccountId
        $ClientAlerts = @() #Reset the alert array

        Write-Output "================================================="
        Write-Output "Discovering zones for $CustomerName (Account: $AccountId)..."

        try {
            # ==================================================
            # CLOUDFLARE PAGINATION LOGIC TO AVOID API LIMIT
            # ==================================================
            $AllZones = @()
            $Page = 1
            $TotalPages = 1

            while ($Page -le $TotalPages) {
                Write-Output "  -> Fetching domain list (Page $Page of $TotalPages)..."
                
                #Fetch up to 50 zones per page (Cloudflare's max limit for this endpoint)
                $ZonesUrl = "https://api.cloudflare.com/client/v4/zones?account.id=$AccountId&per_page=50&page=$Page"
                $ZonesResponse = Invoke-RestMethod -Uri $ZonesUrl -Method Get -Headers $Headers -MaximumRetryCount $ApiRetryCount -RetryIntervalSec $ApiRetryWaitSeconds -ErrorAction Stop
                
                if ($ZonesResponse.result) {
                    $AllZones += $ZonesResponse.result
                }

                #Update the total pages based on Cloudflare's result_info
                if ($ZonesResponse.result_info.total_pages) {
                    $TotalPages = $ZonesResponse.result_info.total_pages
                }

                $Page++
            }
            # ==================================================

            $ZoneCount = $AllZones.Count
            if ($ZoneCount -eq 0) {
                Write-Warning "No domains found in Cloudflare for $CustomerName. Skipping."
                continue
            }

            Write-Output "Found $ZoneCount total domains for $CustomerName."

            #List this customer's existing backups once. A domain is only treated as a first-time backup when its
            #blob is genuinely not in this list - a failed download is an error, never "no previous backup".
            $ExistingBlobs = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            Get-AzStorageBlob -Context $StorageContext -Container $ContainerName -Prefix "$CustomerName/" -ErrorAction Stop |
                ForEach-Object { [void] $ExistingBlobs.Add($_.Name) }

            $FailedZoneCount = 0

            #Loop through every discovered domain in the account
            foreach ($Zone in $AllZones) {
                $ZoneId = $Zone.id
                $DomainName = $Zone.name
                $BlobName = "$CustomerName/$DomainName-dns.txt"

                Write-Output "  -> Exporting DNS for $DomainName..."

                $ExportUrl = "https://api.cloudflare.com/client/v4/zones/$ZoneId/dns_records/export"
                $TempFileNew = "$env:TEMP\$CustomerName-$DomainName-new.txt"
                $TempFileOld = "$env:TEMP\$CustomerName-$DomainName-old.txt"

                #Each domain has its own try/catch, so one failing domain does not stop the rest of the customer's domains
                try {
                    #Download the NEW backup from Cloudflare
                    Invoke-RestMethod -Uri $ExportUrl -Method Get -Headers $Headers -OutFile $TempFileNew -MaximumRetryCount $ApiRetryCount -RetryIntervalSec $ApiRetryWaitSeconds -ErrorAction Stop

                    #Download the OLD backup from Azure (if it exists). If this fails the domain is skipped with an alert,
                    #and the existing backup is left alone so the next run still compares against it.
                    $BlobExists = $ExistingBlobs.Contains($BlobName)
                    if ($BlobExists) {
                        Get-AzStorageBlobContent -Context $StorageContext -Container $ContainerName -Blob $BlobName -Destination $TempFileOld -Force -ErrorAction Stop | Out-Null
                    }
                    else {
                        Write-Output "  -> No previous backup found. First time backing up this domain."
                    }

                    #Perform the Drift Analysis (If an old backup exists)
                    if ($BlobExists) {
                        #Read files, stripping out comments (;), empty lines, AND dynamically changing SOA records - otherwise it will detect drift every time :D
                        $OldRecords = Get-Content $TempFileOld | Where-Object { $_ -notmatch '^\s*;' -and $_ -notmatch '\s+IN\s+SOA\s+' -and $_.Trim() -ne '' }
                        $NewRecords = Get-Content $TempFileNew | Where-Object { $_ -notmatch '^\s*;' -and $_ -notmatch '\s+IN\s+SOA\s+' -and $_.Trim() -ne '' }

                        #Compare the two updated arrays
                        $Diff = Compare-Object -ReferenceObject $OldRecords -DifferenceObject $NewRecords

                        if ($Diff) {
                            Write-Output "  -> DRIFT DETECTED for $DomainName!"
                            $DriftDetails = "<strong>$DomainName</strong><ul>"
                        
                            #Output the exact differences to the console/log and build HTML payload
                            foreach ($Change in $Diff) {
                                if ($Change.SideIndicator -eq "=>") {
                                    Write-Output "     [+] ADDED: $($Change.InputObject)"
                                    $DriftDetails += "<li><span style='color:green;'>[+] ADDED:</span> $($Change.InputObject)</li>"
                                }
                                else {
                                    Write-Output "     [-] REMOVED: $($Change.InputObject)"
                                    $DriftDetails += "<li><span style='color:red;'>[-] REMOVED:</span> $($Change.InputObject)</li>"
                                }
                            }
                            $DriftDetails += "</ul>"
                            $ClientAlerts += $DriftDetails
                        }
                        else {
                            Write-Output "  -> No DNS drift detected. Configuration matches last backup."
                        }
                    }

                    #Upload the NEW file to Blob Storage - this is the backup bit - even if drift is detected, we want to update the backup to the latest state for next time. Won't delete old version.
                    Write-Output "  -> Committing new backup to Azure Blob Storage..."
                    Set-AzStorageBlobContent -Context $StorageContext `
                        -Container $ContainerName `
                        -File $TempFileNew `
                        -Blob $BlobName `
                        -Force -ErrorAction Stop | Out-Null
                }
                catch {
                    $FailedZoneCount++
                    $ZoneError = $_.Exception.Message
                    Write-Error "Failed backing up $DomainName for $CustomerName. Error: $ZoneError" -ErrorAction Continue
                    $ClientAlerts += "<p><strong>Backup Error:</strong> $DomainName was not backed up on this run. Details: $ZoneError</p>"
                }
                finally {
                    #Clean up local temp files
                    Remove-Item -Path $TempFileNew, $TempFileOld -ErrorAction SilentlyContinue
                }
            }

            if ($FailedZoneCount -gt 0) {
                $FailedCustomers += $CustomerName
                Write-Warning "$FailedZoneCount of $ZoneCount domains failed for $CustomerName."
            }
            else {
                Write-Output "Successfully backed up all domains for $CustomerName."
            }
        }
        catch {
            $ErrorMessage = $_.Exception.Message
            Write-Error "Failed processing account $CustomerName. Error: $ErrorMessage" -ErrorAction Continue
            $FailedCustomers += $CustomerName
            $ClientAlerts += "<p><strong>Critical Error:</strong> Failed to process Cloudflare account. Details: $ErrorMessage</p>"
        }

        # =========================================================================
        # TRIGGER EMAIL IF ALERTS MADE ABOVE
        # =========================================================================
        if ($ClientAlerts.Count -gt 0) {
            Write-Output "Triggering Service Desk ticket for $CustomerName..."
            
            $EmailPayload = @{
                CustomerName = $CustomerName
                Subject      = "Cloudflare DNS Alert: Action Required for $CustomerName"
                HtmlBody     = "<h3>DNS Changes or Errors Detected</h3>" + ($ClientAlerts -join "<br>")
            } | ConvertTo-Json -Depth 10

            try {
                Invoke-RestMethod -Uri $EmailWebhookUrl -Method Post -ContentType "application/json" -Body $EmailPayload -ErrorAction Stop
                Write-Output "Ticket generated successfully."
            }
            catch {
                Write-Error "Failed to trigger email webhook for $CustomerName : $($_)"
            }
        }
        else {
            Write-Output "Zero drift or errors. No ticket required for $CustomerName."
        }
    }

    Write-Output "================================================="
    Write-Output "Global backup run complete."

    #Fail the job if any customer or domain was not backed up, so the job status never reads "Completed" on a partial run
    if ($FailedCustomers.Count -gt 0) {
        throw "Backup run finished with failures for: $($FailedCustomers -join ', ')"
    }

}
catch {
    #Rethrown so the Automation job ends as "Failed" (the finally block below still runs first).
    #Write-Error alone leaves the job as "Completed", and a failed run then goes unnoticed.
    Write-Error "A critical error occurred during the backup run: $_" -ErrorAction Continue
    throw
}
finally {
    # =========================================================================
    # CLEAN UP FIREWALLS AFTER SCRIPT - (Will run even if the above scripts fail for whatever reason) 
    # =========================================================================
    Write-Output "Securing environment: Removing worker IP from firewalls..."
    
    Remove-AzKeyVaultNetworkRule -VaultName $VaultName -IpAddressRange "$WorkerIP/32" -ErrorAction Continue | Out-Null
    Remove-AzStorageAccountNetworkRule -ResourceGroupName $BackupResourceGroupName -Name $BackupStorageAccountName -IPAddressOrRange $WorkerIP -ErrorAction Continue | Out-Null
    
    Write-Output "Environment secured."
}