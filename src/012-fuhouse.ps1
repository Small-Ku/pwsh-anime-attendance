####################
# Fuhouse (boylove.cc)
####################

function Select-FuhouseCookie {
	param($Profile)

	$jar = @{}
	$cookieString = [string]$Profile.cookies
	foreach ($c in ($cookieString -split ';')) {
		$pair = $c.Trim() -split '=', 2
		if ($pair.Count -eq 2) { $jar[$pair[0]] = $pair[1] }
	}
	# Rotation requires exactly one correctly named and bounded PHP session ID.
	$seed = $null
	if ([regex]::Matches($cookieString, '(?i)(?:^|;)[ \t]*PHPSESSID[ \t]*=').Count -eq 1) {
		$match = [regex]::Match($cookieString, '(?:^|;)[ \t]*PHPSESSID[ \t]*=[ \t]*(?<id>[A-Za-z0-9,-]{16,256})(?=[ \t]*(?:;|$))')
		if ($match.Success) { $seed = $match.Groups['id'] }
	}
	$sessionIds = @([regex]::Matches($cookieString, '(?:^|;)[ \t]*(?i:PHPSESSID)[ \t]*=[ \t]*(?<id>[A-Za-z0-9,-]{16,256})(?=[ \t]*(?:;|$))') | ForEach-Object { $_.Groups['id'].Value })
	return @{ IsValid = $jar.ContainsKey('PHPSESSID'); Jar = $jar; Seed = $seed; SessionIds = $sessionIds }
}

function Get-FuhouseSessionId {
	param($Session, [uri]$ProfileUri)
	$cookies = @($Session.Cookies.GetCookies($ProfileUri) | Where-Object { $_.Name -ceq 'PHPSESSID' -and -not $_.Expired })
	foreach ($cookie in $cookies) { Register-LogSecret -Secret $cookie.Value -Label 'token' }
	if ($cookies.Count) { Register-GitHubLogMasks }
	if ($cookies.Count -eq 1 -and $cookies[0].Value -cmatch '^[A-Za-z0-9,-]{16,256}$') { return $cookies[0].Value }
}

function Get-FuhouseProfileEvidence {
	param($Page, [uri]$ProfileUri)
	$displayName = 'Unknown'
	$uid = 'Unknown'
	$content = $Page.Content
	# The actual profile endpoint can return HTML inside a JSON string.
	# Decode only that scalar envelope; preserve all existing identity checks.
	if ([string]$Page.ContentType -match '^application/json(?:\s*;|$)' -and ([string]$content).TrimStart().StartsWith('"')) {
		try {
			$decoded = ConvertFrom-Json -InputObject ([string]$content) -ErrorAction Stop
			if ($decoded -is [string]) { $content = $decoded }
		} catch {}
	}
	if ($content -match 'class="namebars"[^>]*>\s*([^\s<]+)\s*</a>' -or
		$content -match 'class="name"[^>]*>\s*([^\s<]+)\s*</p>') { $displayName = $Matches[1].Trim() }
	$uids = @([regex]::Matches([string]$content, '__PC_HISTORY_UID\s*=\s*(\d+)') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
	if ($uids.Count -eq 1) { $uid = $uids[0] }
	$uri = $Page.FinalUri
	$verified = $Page.StatusCode -eq 200 -and $uri -and $uri.IsAbsoluteUri -and
		$uri.Scheme -eq 'https' -and $uri.Authority -eq $ProfileUri.Authority -and
		$uri.AbsolutePath -ceq $ProfileUri.AbsolutePath -and -not $uri.UserInfo -and
		$uid -cmatch '^[0-9]{1,32}$' -and $displayName -cne 'Unknown'
	return @{ DisplayName = $displayName; Uid = $uid; Verified = $verified }
}

function Sync-FuhouseSessionRotation {
	param($Session, [uri]$ProfileUri, $Headers, [string]$UserAgent, $Profiie, $Seed, [string]$Uid)
	# Verify the exact changed session against the account observed this run.
	try {
		for ($attempt = 0; $attempt -lt 2; $attempt++) {
			$candidate = Get-FuhouseSessionId -Session $Session -ProfileUri $ProfileUri
			if (-not $candidate) { break }
			if ($candidate -ceq $Seed.Value) { return 'Unchanged' }
			$page = Invoke-FuhouseRequest -Uri $ProfileUri.AbsoluteUri -Method 'Get' -Headers $Headers -UserAgent $UserAgent -Session $Session -ProfilePage
			$identity = Get-FuhouseProfileEvidence -Page $page -ProfileUri $ProfileUri
			if (-not $identity.Verified -or $identity.Uid -cne $Uid) { break }
			if ($candidate -cne (Get-FuhouseSessionId -Session $Session -ProfileUri $ProfileUri)) { continue }

			# Update the same in-memory configuration as Skland and Discord.
			# Never reuse another profile's session or save an unbound profile.
			$original = $Profiie.cookies
			$bound = $false
			foreach ($profile in $script:conf.profiles) {
				if ($profile.platform -ine 'fuhouse') { continue }
				if ([object]::ReferenceEquals($profile, $Profiie)) { $bound = $true; continue }
				if ((Select-FuhouseCookie -Profile $profile).SessionIds -ccontains $candidate) { return 'Unconfirmed' }
			}
			if (-not $bound -or -not $script:AnimeAttendanceConfigPath) { break }
			$Profiie.cookies = $original.Substring(0, $Seed.Index) + $candidate + $original.Substring($Seed.Index + $Seed.Length)
			try { Save-AnimeAttendanceConfig -Config $script:conf -Path $script:AnimeAttendanceConfigPath }
			catch { $Profiie.cookies = $original; throw }
			return 'Persisted'
		}
	}
	catch {}
	return 'Unconfirmed'
}

function Invoke-FuhouseRequest {
	param(
		[string]$Uri,
		[string]$Method = 'Post',
		[string]$Body = $null,
		$Headers,
		[string]$UserAgent,
		$Session,
		[switch]$ProfilePage
	)

	$params = @{
		Method     = $Method
		Uri        = $Uri
		Headers    = $Headers
		UserAgent  = $UserAgent
		WebSession = $Session
	}

	if ($Method -eq 'Post' -and $null -ne $Body) {
		$params['Body'] = $Body
		$params['ContentType'] = 'application/x-www-form-urlencoded; charset=UTF-8'
	}

	if ($ProfilePage) {
		# Capture only the profile response envelope. Never log Cookie values,
		# response HTML, Location query strings or authentication material.
		$before = $Session.Cookies.GetCookies([uri]$Uri)['PHPSESSID']
		$beforeValue = if ($before) { $before.Value } else { $null }
		try { $response = Invoke-WebRequest @params -UseBasicParsing }
		finally {
			Get-FuhouseSessionId -Session $Session -ProfileUri ([uri]$Uri) | Out-Null
		}
		$after = $Session.Cookies.GetCookies([uri]$Uri)['PHPSESSID']
		$cookieState = if (-not $after) { 'Missing' }
			elseif ($beforeValue -cne $after.Value) { 'Changed' }
			else { 'Unchanged' }
		$finalUri = $null
		if ($response.BaseResponse.RequestMessage) { $finalUri = $response.BaseResponse.RequestMessage.RequestUri }
		elseif ($response.BaseResponse.ResponseUri) { $finalUri = $response.BaseResponse.ResponseUri }
		return [pscustomobject]@{
			Content = $response.Content
			StatusCode = [int]$response.StatusCode
			FinalUri = $finalUri
			ContentType = [string]$response.Headers['Content-Type']
			SessionCookieState = $cookieState
			HasSetCookie = [bool]$response.Headers['Set-Cookie']
		}
	}
	try { $res = Invoke-RestMethod @params }
	finally {
		$profileUri = [uri]::new([uri]$Uri, '/home/user/index.html')
		Get-FuhouseSessionId -Session $Session -ProfileUri $profileUri | Out-Null
	}
	if ($res -is [string] -and ($res -like '*{*' -or $res -like '*[*')) {
		try { $res = $res | ConvertFrom-Json } catch {}
	}
	return $res
}

function Get-FuhouseTaskClaimState {
	param($Response)

	$code = 0
	if ($null -ne $Response -and $null -ne $Response.code) { [void][int]::TryParse("$($Response.code)", [ref]$code) }
	switch ($code) {
		200 { return 'Claimed' }
		400 { return 'AlreadyClaimed' }
		401 { return 'RequirementsNotMet' }
		default { return 'Unknown' }
	}
}

function Get-FuhouseErrorSummary {
	param([System.Management.Automation.ErrorRecord]$ErrorRecord)
	$exception = $ErrorRecord.Exception
	$summary = $exception.GetType().Name
	$status = Get-AnimeAttendanceProperty -Object (Get-AnimeAttendanceProperty -Object $exception -Name 'Response') -Name 'StatusCode'
	if ($status -is [System.Net.HttpStatusCode]) {
		$summary += " (HTTP $([int]$status))"
	}
	return $summary
}

function Invoke-FuhouseAttendance {
	param($Profiie, $Config, $Embed, $IsReusing)

	# Merge user-defined localization texts with defaults at the beginning
	$discordText = @{
		missing_cookie             = "Missing or invalid cookies (PHPSESSID required)"
		connection_error           = "Connection error occurred"
		failed_fetch_page          = "Failed to fetch user page: {0}"
		session_expired            = "Session expired, please update cookies."
		daily_sign_in              = "Daily Sign-In"
		sign_in_failed             = "Sign-in failed (code: {0})"
		connection_failed          = "Connection failed: {0}"
		ads_task                   = "Ads Task"
		ads_task_claim_failed      = "Claim failed (code: {0})"
		reading_task               = "Reading Task"
		no_available_chapters      = "No chapters available to read"
		reading_task_claim_failed  = "Claim failed (code: {0})"
	}
	if ($Config.discord_text) {
		foreach ($prop in $Config.discord_text.psobject.properties) {
			if ($null -ne $prop.Value -and $prop.Value -ne "") {
				$discordText[$prop.Name] = $prop.Value
			}
		}
	}

	$cookieResult = Select-FuhouseCookie -Profile $Profiie
	if (-not $cookieResult.IsValid) {
		$logMsg = Format-LogIdentity -Value $Profiie.console_name -Label 'console_name'
		Out-Log -Level 'ERROR' -Message "Invalid cookie format for Fuhouse profile: $logMsg"
		$Embed.title = "Fuhouse: $logMsg"
		$Embed.fields += @{ 'name' = 'Error'; 'value' = $discordText.missing_cookie; 'inline' = $false }
		return New-AttendanceProfileFailure -Platform 'fuhouse' -Reason 'InvalidConfiguration' -Message 'Fuhouse account validation failed'
	}

	$items = @()
	$jar = $cookieResult.Jar
	$userAgent = if ($Config.user_agent) { $Config.user_agent } else { "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36" }
	$baseUrl = if ($Config.base_url) { $Config.base_url.TrimEnd('/') } else { "https://boylove.cc" }
	$seed = $cookieResult.Seed
	if (-not $seed -or $jar['PHPSESSID'] -cne $seed.Value) {
		return New-AttendanceProfileFailure -Platform 'fuhouse' -Reason 'InvalidConfiguration' -Message 'Fuhouse profile session selection is ambiguous'
	}
	foreach ($profile in $script:conf.profiles) {
		if ($profile.platform -ieq 'fuhouse' -and -not [object]::ReferenceEquals($profile, $Profiie) -and
			(Select-FuhouseCookie -Profile $profile).SessionIds -ccontains $seed.Value) {
			return New-AttendanceProfileFailure -Platform 'fuhouse' -Reason 'InvalidConfiguration' -Message 'Multiple Fuhouse profiles share a session'
		}
	}
	$profileUri = [uri]"$baseUrl/home/user/index.html"
	if ($profileUri.Scheme -ne 'https' -or $profileUri.Authority -ne 'boylove.cc' -or
		$profileUri.UserInfo -or $profileUri.AbsolutePath -cne '/home/user/index.html') {
		return New-AttendanceProfileFailure -Platform 'fuhouse' -Reason 'InvalidConfiguration' -Message 'Session verification requires the configured Fuhouse origin'
	}
	$session = New-WebSession -Cookies $jar -For $baseUrl
	Get-FuhouseSessionId -Session $session -ProfileUri $profileUri | Out-Null
	$headers = @{
		'Accept'            = 'application/json, text/plain, */*'
		'Accept-Language'   = 'en-US,en;q=0.9'
		'X-Requested-With'  = 'XMLHttpRequest'
		'Origin'            = $baseUrl
		'Referer'           = "$baseUrl/home/signup"
	}

	# 1. Fetch user profile page to verify session, extract nickname, and extract stable UID
	Out-Log -Level 'DEBUG' -Message "[Fuhouse] Fetching user profile page to extract nickname and UID..."
	try {
		$page = Invoke-FuhouseRequest -Uri "$baseUrl/home/user/index.html" -Method 'Get' -Headers $headers -UserAgent $userAgent -Session $session -ProfilePage
	}
	catch {
		$err = $_
		$httpStatus = if ($err.Exception.Response -and $err.Exception.Response.StatusCode) {
			[int]$err.Exception.Response.StatusCode
		} else { 0 }
		if ($httpStatus -eq 401) {
			Out-Log -Level 'ERROR' -Message '[Fuhouse] Profile request returned HTTP 401'
			$Embed.title = 'Fuhouse: Authentication Rejected'
			$Embed.description = $discordText.session_expired
			return New-AttendanceProfileFailure -Platform 'fuhouse' -Reason 'AuthenticationFailed' -Message 'Fuhouse profile request returned HTTP 401'
		}
		Out-Log -Level 'ERROR' -Message "[Fuhouse] Failed to fetch user page (HTTP status: $httpStatus)"
		
		$Embed.title = "Fuhouse: Connection Error"
		$Embed.description = $discordText.connection_error
		$Embed.fields += @{ 'name' = 'Error'; 'value' = ($discordText.failed_fetch_page -f "HTTP status $httpStatus"); 'inline' = $false }
		return New-AttendanceProfileFailure -Platform 'fuhouse' -Reason 'TransportError' -Message 'Fuhouse account validation failed'
	}

	$identity = Get-FuhouseProfileEvidence -Page $page -ProfileUri $profileUri
	$displayName = $identity.DisplayName
	$uid = $identity.Uid

	if ($uid -eq "Unknown" -or $displayName -eq "Unknown") {
		# Missing HTML markers do not prove the server rejected the session.
		# Explicit HTTP rejection or same-origin redirect to a login route is
		# a separate outcome from changed profile markup or an interstitial.
		$loginRedirect = $false
		if ($page.FinalUri -and $page.FinalUri.IsAbsoluteUri) {
			$origin = [uri]$baseUrl
			$loginRedirect = $page.FinalUri.Scheme -eq $origin.Scheme -and
				$page.FinalUri.Authority -eq $origin.Authority -and
				$page.FinalUri.AbsolutePath -match '(?i)/(login|signin|sign-in)([./]|$)'
		}
		$logMsg = Format-LogIdentity -Value $Profiie.console_name -Label 'console_name'
		$contentType = if ($page.ContentType) { ([string]$page.ContentType -split ';', 2)[0].Trim().ToLowerInvariant() } else { 'unknown' }
		$contentBytes = [System.Text.Encoding]::UTF8.GetByteCount([string]$page.Content)
		Out-Log -Level 'ERROR' -Message "Fuhouse profile evidence missing for $logMsg (http=$($page.StatusCode), contentType=$contentType, contentBytes=$contentBytes, loginRedirect=$loginRedirect, uidPresent=$($uid -ne 'Unknown'), namePresent=$($displayName -ne 'Unknown'), sessionCookieState=$($page.SessionCookieState), hasSetCookie=$($page.HasSetCookie))"
		if ($loginRedirect) {
			$Embed.title = 'Fuhouse: Session Expired'
			$Embed.description = 'Profile redirected to login'
			$Embed.fields += @{ 'name' = 'Error'; 'value' = $discordText.session_expired; 'inline' = $false }
			return New-AttendanceProfileFailure -Platform 'fuhouse' -Reason 'AuthenticationFailed' -Message 'Fuhouse profile redirected to login'
		}
		$Embed.title = 'Fuhouse: Profile Unverified'
		$Embed.description = 'Profile markers unavailable; session expiration is not confirmed.'
		$Embed.fields += @{ 'name' = 'Error'; 'value' = 'Profile not verified; check response contract before changing cookies.'; 'inline' = $false }
		return New-AttendanceProfileFailure -Platform 'fuhouse' -Reason 'ProfileEvidenceMissing' -Message 'Fuhouse profile identity could not be verified'
	}

	if (-not $identity.Verified) {
		Out-Log -Level 'ERROR' -Message '[Fuhouse] Original profile account could not be verified; attendance not attempted.'
		$Embed.title = 'Fuhouse: Account Unverified'
		return New-AttendanceProfileFailure -Platform 'fuhouse' -Reason 'ProfileEvidenceMissing' -Message 'Original Fuhouse account could not be verified'
	}
	Out-Log -Level 'DEBUG' -Message "[Fuhouse] Profile verified (http=$($page.StatusCode), sessionCookieState=$($page.SessionCookieState), hasSetCookie=$($page.HasSetCookie))"
	$logDisplayName = Format-LogIdentity -Value $displayName -Label 'account' -Key $uid
	Register-LogSecret -Secret $displayName -Label 'nickname'
	Register-LogSecret -Secret $uid -Label 'uid'
	Register-GitHubLogMasks
	$Embed.title = "Fuhouse: $displayName"
	if ($uid -ne "Unknown") {
		$Embed.description = "ID: ||$uid||"
	} else {
		$Embed.description = ""
	}
	Out-Log -Level 'INFO' -Message "Checking $logDisplayName in for Fuhouse"

	# 2. Perform daily sign-in
	$signInMsg = ""
	$signKind = 'Failed'
	try {
		$signInResult = Invoke-FuhouseRequest -Uri "$baseUrl/home/Api/signupNew.html" -Body "td=&auto=true&type=1&autoSign=false" -Headers $headers -UserAgent $userAgent -Session $session
		Out-Log -Level 'DEBUG' -Message "[$logDisplayName] Sign-in response: $(Format-LogObject -InputObject $signInResult)"
		
		if ($signInResult.code -eq 2000 -or $signInResult.code -eq 400) {
			$signKind = if ($signInResult.code -eq 400) { 'AlreadySigned' } else { 'Signed' }
			$signInMsg = $signInResult.msg
			Out-Log -Level 'INFO' -Message "[$logDisplayName] $signInMsg"
		}
		else {
			$errorCode = 0
			$safeCode = if ([int]::TryParse([string]$signInResult.code, [ref]$errorCode)) { $errorCode } else { 'Unknown' }
			$signInMsg = $discordText.sign_in_failed -f $safeCode
			Out-Log -Level 'ERROR' -Message "[$logDisplayName] $signInMsg"
		}
	}
	catch {
		$err = $_
		$errorSummary = Get-FuhouseErrorSummary -ErrorRecord $err
		$signInMsg = $discordText.connection_failed -f $errorSummary
		Out-Log -Level 'ERROR' -Message "[$logDisplayName] Sign-in exception: $errorSummary"
	}

	$Embed.fields += @{ 'name' = $discordText.daily_sign_in; 'value' = $signInMsg; 'inline' = $true }
	if ($signKind -eq 'Failed') {
		$items += New-AttendanceItemResult -Kind 'Failed' -Identity 'Fuhouse sign-in' -Reason 'CheckInUnconfirmed' -Detail 'Daily sign-in failed'
	}
	else {
		$items += New-AttendanceItemResult -Kind $signKind -Identity 'Fuhouse sign-in'
	}

	# 3. Perform Ads Task (taskid=1)
	$adsMsg = ""
	$adsClaimState = 'Failed'
	Out-Log -Level 'INFO' -Message "[$logDisplayName] Checking $($discordText.ads_task) status..."
	try {
		$claimAds = Invoke-FuhouseRequest -Uri "$baseUrl/home/signup/completetask" -Body "taskid=1" -Headers $headers -UserAgent $userAgent -Session $session
		$adsClaimState = Get-FuhouseTaskClaimState -Response $claimAds
		if ($adsClaimState -eq 'AlreadyClaimed') {
			$adsMsg = $claimAds.msg
			Out-Log -Level 'INFO' -Message "[$logDisplayName] $($discordText.ads_task): $adsMsg (Skipped execution)"
		}
		elseif ($adsClaimState -eq 'Claimed') {
			$adsMsg = $claimAds.msg
			Out-Log -Level 'INFO' -Message "[$logDisplayName] $($discordText.ads_task): $adsMsg (Claimed successfully)"
		}
		else {
			Out-Log -Level 'INFO' -Message "[$logDisplayName] Executing $($discordText.ads_task) (Task 1)..."
			for ($i = 1; $i -le 5; $i++) {
				Out-Log -Level 'DEBUG' -Message "[$logDisplayName] Triggering $($discordText.ads_task) ($i/5)"
				$null = Invoke-FuhouseRequest -Uri "$baseUrl/home/signup/recads" -Body "taskid=1" -Headers $headers -UserAgent $userAgent -Session $session
				Start-Sleep -Seconds 1
			}
			
			$claimAds = Invoke-FuhouseRequest -Uri "$baseUrl/home/signup/completetask" -Body "taskid=1" -Headers $headers -UserAgent $userAgent -Session $session
			$adsClaimState = Get-FuhouseTaskClaimState -Response $claimAds
			if ($adsClaimState -eq 'Claimed' -or $adsClaimState -eq 'AlreadyClaimed') {
				$adsMsg = $claimAds.msg
				Out-Log -Level 'INFO' -Message "[$logDisplayName] $($discordText.ads_task): $adsMsg"
			}
			else {
				$errorCode = 0
				$safeCode = if ([int]::TryParse([string]$claimAds.code, [ref]$errorCode)) { $errorCode } else { 'Unknown' }
				$adsMsg = $discordText.ads_task_claim_failed -f $safeCode
				Out-Log -Level 'WARN' -Message "[$logDisplayName] $($discordText.ads_task): $adsMsg"
			}
		}
	}
	catch {
		$err = $_
		$errorSummary = Get-FuhouseErrorSummary -ErrorRecord $err
		$adsMsg = $discordText.connection_failed -f $errorSummary
		Out-Log -Level 'ERROR' -Message "[$logDisplayName] Ads Task exception: $errorSummary"
	}

	$Embed.fields += @{ 'name' = $discordText.ads_task; 'value' = $adsMsg; 'inline' = $true }
	if ($adsClaimState -in @('Claimed', 'AlreadyClaimed')) {
		$items += New-AttendanceItemResult -Kind 'Signed' -Identity 'Fuhouse ads task'
	}
	else {
		$items += New-AttendanceItemResult -Kind 'Failed' -Identity 'Fuhouse ads task' -Reason 'TaskUnconfirmed' -Detail 'Ads task claim not confirmed'
	}

	# 4. Perform Reading Task (taskid=2)
	$readingMsg = ""
	$readingClaimState = 'Failed'
	Out-Log -Level 'INFO' -Message "[$logDisplayName] Checking $($discordText.reading_task) status..."
	try {
		$claimReading = Invoke-FuhouseRequest -Uri "$baseUrl/home/signup/completetask" -Body "taskid=2" -Headers $headers -UserAgent $userAgent -Session $session
		$readingClaimState = Get-FuhouseTaskClaimState -Response $claimReading
		if ($readingClaimState -eq 'AlreadyClaimed') {
			$readingMsg = $claimReading.msg
			Out-Log -Level 'INFO' -Message "[$logDisplayName] $($discordText.reading_task): $readingMsg (Skipped execution)"
		}
		elseif ($readingClaimState -eq 'Claimed') {
			$readingMsg = $claimReading.msg
			Out-Log -Level 'INFO' -Message "[$logDisplayName] $($discordText.reading_task): $readingMsg (Claimed successfully)"
		}
		else {
			Out-Log -Level 'INFO' -Message "[$logDisplayName] Executing $($discordText.reading_task) (Task 2)..."
			# Get daily updated books via API
			$dailyRes = Invoke-FuhouseRequest -Uri "$baseUrl/home/Api/getDailyUpdate.html" -Method 'Post' -Body "widx=11&limit=18&page=0&lastpage=" -Headers $headers -UserAgent $userAgent -Session $session
			
			$bookIds = @()
			if ($dailyRes -and $dailyRes.code -eq 200 -and $null -ne $dailyRes.result) {
				foreach ($item in $dailyRes.result) {
					if ($item.id) {
						$bookIds += $item.id
					}
				}
			}
			
			# If API didn't return books, fallback to parsing static page
			if ($bookIds.Count -eq 0) {
				Out-Log -Level 'WARN' -Message "[$logDisplayName] No books found via API, trying fallback parsing..."
				$dailyHtml = Invoke-FuhouseRequest -Uri "$baseUrl/home/index/dailyupdate1" -Method 'Get' -Headers $headers -UserAgent $userAgent -Session $session
				$matches = [regex]::Matches($dailyHtml, '/home/book/index/id/(\d+)')
				foreach ($m in $matches) {
					$bookIds += $m.Groups[1].Value
				}
				$bookIds = $bookIds | Select-Object -Unique
			}

			# Now find chapters from the books
			$chaptersToRead = @()
			foreach ($bookId in $bookIds) {
				if ($chaptersToRead.Count -ge 5) {
					break
				}
				
				$bookUrl = "$baseUrl/home/book/index/id/$bookId"
				Out-Log -Level 'DEBUG' -Message "[$logDisplayName] Fetching book detail to get chapters: $bookUrl"
				try {
					$bookHtml = Invoke-FuhouseRequest -Uri $bookUrl -Method 'Get' -Headers $headers -UserAgent $userAgent -Session $session
					# Parse chapter IDs from embedded JSON list
					$matches = [regex]::Matches($bookHtml, 'id\\":(\d+)')
					$bookChapters = @()
					foreach ($m in $matches) {
						$bookChapters += $m.Groups[1].Value
					}
					$bookChapters = $bookChapters | Select-Object -Unique
					
					# Add to chapters to read
					foreach ($cid in $bookChapters) {
						if ($chaptersToRead.Count -ge 5) {
							break
						}
						$chaptersToRead += @{ bookId = $bookId; chapterId = $cid }
					}
				}
				catch {
					Out-Log -Level 'WARN' -Message "[$logDisplayName] Failed to fetch chapters for book ($bookId) - $(Get-FuhouseErrorSummary -ErrorRecord $_)"
				}
			}

			if ($chaptersToRead.Count -eq 0) {
				$readingMsg = $discordText.no_available_chapters
				Out-Log -Level 'ERROR' -Message "[$logDisplayName] $($discordText.reading_task): $readingMsg"
			}
			else {
				$readSuccess = 0
				$readCount = $chaptersToRead.Count
				for ($i = 0; $i -lt $readCount; $i++) {
					$task = $chaptersToRead[$i]
					$bookId = $task.bookId
					$chapterId = $task.chapterId
					$chapterUrl = "$baseUrl/home/book/capter/id/$chapterId"
					Out-Log -Level 'INFO' -Message "[$logDisplayName] Reading chapter ($($i+1)/$readCount): ID $chapterId (Book $bookId)"

					# Fetch chapter page to trigger any potential cookies/headers setup
					$null = Invoke-FuhouseRequest -Uri $chapterUrl -Method 'Get' -Headers $headers -UserAgent $userAgent -Session $session

					Out-Log -Level 'INFO' -Message "[$logDisplayName] Waiting 10 seconds to satisfy reading duration..."
					Start-Sleep -Seconds 10

					$readRes = Invoke-FuhouseRequest -Uri "$baseUrl/home/book/update_read_count" -Body "bookId=$bookId&chapterId=$chapterId" -Headers $headers -UserAgent $userAgent -Session $session
					$readResStr = "$readRes"
					Out-Log -Level 'DEBUG' -Message "[$logDisplayName] Update read count response: $readResStr"
					if ($readResStr -match '^\d+$' -or $readResStr -eq "success") {
						$readSuccess++
					}
				}

				Out-Log -Level 'DEBUG' -Message "[$logDisplayName] Completed reading $readSuccess/5 chapters."
				
				$claimReading = Invoke-FuhouseRequest -Uri "$baseUrl/home/signup/completetask" -Body "taskid=2" -Headers $headers -UserAgent $userAgent -Session $session
				$readingClaimState = Get-FuhouseTaskClaimState -Response $claimReading
				if ($readingClaimState -eq 'Claimed' -or $readingClaimState -eq 'AlreadyClaimed') {
					$readingMsg = $claimReading.msg
					Out-Log -Level 'INFO' -Message "[$logDisplayName] $($discordText.reading_task): $readingMsg"
				}
				else {
					$errorCode = 0
					$safeCode = if ([int]::TryParse([string]$claimReading.code, [ref]$errorCode)) { $errorCode } else { 'Unknown' }
					$readingMsg = $discordText.reading_task_claim_failed -f $safeCode
					Out-Log -Level 'WARN' -Message "[$logDisplayName] $($discordText.reading_task): $readingMsg"
				}
			}
		}
	}
	catch {
		$err = $_
		$errorSummary = Get-FuhouseErrorSummary -ErrorRecord $err
		$readingMsg = $discordText.connection_failed -f $errorSummary
		Out-Log -Level 'ERROR' -Message "[$logDisplayName] Reading Task exception: $errorSummary"
	}

	$Embed.fields += @{ 'name' = $discordText.reading_task; 'value' = $readingMsg; 'inline' = $true }
	if ($readingClaimState -in @('Claimed', 'AlreadyClaimed')) {
		$items += New-AttendanceItemResult -Kind 'Signed' -Identity 'Fuhouse reading task'
	}
	else {
		$items += New-AttendanceItemResult -Kind 'Failed' -Identity 'Fuhouse reading task' -Reason 'TaskUnconfirmed' -Detail 'Reading task claim not confirmed'
	}

	$rotationResult = Sync-FuhouseSessionRotation -Session $session -ProfileUri $profileUri -Headers $headers -UserAgent $userAgent -Profiie $Profiie -Seed $seed -Uid $uid
	if ($rotationResult -eq 'Unconfirmed') {
		Out-Log -Level 'ERROR' -Message '[Fuhouse] Session persistence was not confirmed; existing secret was not replaced.'
		$Embed.fields += @{ name = 'Session persistence'; value = 'Replacement session could not be safely saved'; inline = $false }
		$items += New-AttendanceItemResult -Kind 'Failed' -Identity 'Fuhouse session persistence' -Reason 'SessionRotationUnconfirmed'
	}
	else { Out-Log -Level 'INFO' -Message "[Fuhouse] Session persistence: $rotationResult" }
	return Complete-AttendanceProfileResult -Platform 'fuhouse' -Items $items
}
