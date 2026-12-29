BeforeAll {
	. "$PSScriptRoot/../src/000-common.ps1"
	. "$PSScriptRoot/../src/001-discord.ps1"
	. "$PSScriptRoot/../src/002-outcome.ps1"
	. "$PSScriptRoot/../src/012-fuhouse.ps1"
}
Describe 'Fuhouse rotation in the canonical configuration JSON' {
	BeforeEach {
		$script:original = 'synthetic-seed-1234567890'
		$script:replacement = 'synthetic-next-1234567890'
		$script:third = 'synthetic-last-1234567890'
		$script:second = 'second-seed-123456789012'
		$script:secondReplacement = 'second-next-123456789012'
		$script:json = '{"profiles":[{"platform":"fuhouse","cookies":"PHPSESSID=synthetic-seed-1234567890; lang=CN"},{"platform":"hoyolab","ltoken_v2":"synthetic-other-secret","nested":[null,true,3,"unrelated-string"],"big":900719925474099312345},{"platform":"fuhouse","cookies":"dark=N; PHPSESSID=second-seed-123456789012 ; shunt=3"}],"display":{"discord":{"bots":[{"webhook_url":"https://example.invalid/synthetic-secret"}]}},"unknown":{"a":null,"b":[],"label":"keep"}}'
		$script:conf = $script:json | ConvertFrom-Json
		$script:path = Join-Path $TestDrive ('config-' + [guid]::NewGuid().ToString('N') + '.json')
		[IO.File]::WriteAllText($script:path, $script:json, [Text.UTF8Encoding]::new($false))
		$script:AnimeAttendanceConfigPath = $script:path
		$script:profile = $script:conf.profiles[0]
		$script:secondProfile = $script:conf.profiles[2]
		$script:config = [pscustomobject]@{ base_url = 'https://boylove.cc'; user_agent = 'test'; discord_text = $null }
		$script:scenario = 'rotated'
		$script:profileGets = 0
		Mock Invoke-FuhouseRequest {
			$target = [uri]'https://boylove.cc/home/user/index.html'
			$id = Get-FuhouseSessionId -Session $Session -ProfileUri $target
			$isSecond = $id.StartsWith('second-')
			$uid = if ($isSecond) {'67890'} else {'12345'}
			if ($Uri -like '*/home/user/index.html') {
				$script:profileGets++
				$finalUri = $target
				if ($script:scenario -eq 'wrongFinal' -and $id -ceq $script:replacement) { $uid = '56789' }
				if ($script:scenario -eq 'collision') { $uid = '12345' }
				if ($script:scenario -eq 'crossOrigin' -and $id -ceq $script:replacement) { $finalUri = [uri]'https://example.invalid/home/user/index.html' }
				if ($script:scenario -eq 'rotatesAgain' -and $id -ceq $script:replacement) {
					$Session.Cookies.Add([uri]'https://boylove.cc/', [Net.Cookie]::new('PHPSESSID', $script:third))
				}
				$content = "<p class=""name"">Example</p><script>__PC_HISTORY_UID = $uid</script>"
				if ($script:scenario -eq 'ambiguousIdentity') { $content += '<script>__PC_HISTORY_UID = 99999</script>' }
				return [pscustomobject]@{ Content = $content; StatusCode = 200; FinalUri = $finalUri; SessionCookieState = 'Unchanged'; HasSetCookie = $true }
			}
			if ($Uri -like '*/home/Api/signupNew.html') {
				if ($script:scenario -ne 'unchanged') {
					$next = if ($script:scenario -eq 'collision') {$script:second} elseif ($isSecond) {$script:secondReplacement} else {$script:replacement}
					$Session.Cookies.Add([uri]'https://boylove.cc/', [Net.Cookie]::new('PHPSESSID', $next))
				}
				return [pscustomobject]@{ code = 2000; msg = 'signed' }
			}
			if ($Uri -like '*/home/signup/completetask') { return [pscustomobject]@{ code = 400; msg = 'already claimed' } }
			throw 'Unexpected synthetic request'
		}
	}
	It 'persists the original account replacement and preserves every unrelated JSON value' {
		$r = Invoke-FuhouseAttendance -Profiie $script:profile -Config $script:config -Embed (Initialize-DiscordEmbed)
		$r.Kind | Should -Be 'Success'
		$r.Items.Count | Should -Be 3
		$script:profileGets | Should -Be 2
		$expected = [System.Text.Json.Nodes.JsonNode]::Parse($script:json.Replace($script:original,$script:replacement))
		$actual = [System.Text.Json.Nodes.JsonNode]::Parse([IO.File]::ReadAllText($script:path))
		[System.Text.Json.Nodes.JsonNode]::DeepEquals($actual,$expected) | Should -BeTrue
	}
	It 'supports distinct Fuhouse profiles in the same canonical JSON' {
		(Invoke-FuhouseAttendance -Profiie $script:profile -Config $script:config -Embed (Initialize-DiscordEmbed)).Kind | Should -Be 'Success'
		(Invoke-FuhouseAttendance -Profiie $script:secondProfile -Config $script:config -Embed (Initialize-DiscordEmbed)).Kind | Should -Be 'Success'
		$expected = [System.Text.Json.Nodes.JsonNode]::Parse($script:json.Replace($script:original,$script:replacement).Replace($script:second,$script:secondReplacement))
		$actual = [System.Text.Json.Nodes.JsonNode]::Parse([IO.File]::ReadAllText($script:path))
		[System.Text.Json.Nodes.JsonNode]::DeepEquals($actual,$expected) | Should -BeTrue
	}

	It 'never writes an unchanged seed' {
		$script:scenario = 'unchanged'
		(Invoke-FuhouseAttendance -Profiie $script:profile -Config $script:config -Embed (Initialize-DiscordEmbed)).Kind | Should -Be 'Success'
		$script:profileGets | Should -Be 1
		[IO.File]::ReadAllText($script:path) | Should -BeExactly $script:json
	}
	It 'refuses ambiguous account evidence before attendance' {
		$script:scenario = 'ambiguousIdentity'
		(Invoke-FuhouseAttendance -Profiie $script:profile -Config $script:config -Embed (Initialize-DiscordEmbed)).Kind | Should -Be 'Failure'
		Should -Invoke Invoke-FuhouseRequest -Exactly 0 -ParameterFilter { $Uri -like '*/home/Api/signupNew.html' }
	}
	It 'does not overwrite when final identity or origin differs' -TestCases @(@{Scenario='wrongFinal'},@{Scenario='crossOrigin'}) {
		param($Scenario)
		$script:scenario = $Scenario
		$r = Invoke-FuhouseAttendance -Profiie $script:profile -Config $script:config -Embed (Initialize-DiscordEmbed)
		$r.Kind | Should -Be 'PartialFailure'
		@($r.Items | Where-Object Reason -eq 'SessionRotationUnconfirmed').Count | Should -Be 1
		[IO.File]::ReadAllText($script:path) | Should -BeExactly $script:json
	}
	It 'reverifies another replacement before changing the JSON' {
		$script:scenario = 'rotatesAgain'
		(Invoke-FuhouseAttendance -Profiie $script:profile -Config $script:config -Embed (Initialize-DiscordEmbed)).Kind | Should -Be 'Success'
		$script:profileGets | Should -Be 3
		$expected = [System.Text.Json.Nodes.JsonNode]::Parse($script:json.Replace($script:original,$script:third))
		$actual = [System.Text.Json.Nodes.JsonNode]::Parse([IO.File]::ReadAllText($script:path))
		[System.Text.Json.Nodes.JsonNode]::DeepEquals($actual,$expected) | Should -BeTrue
	}
	It 'rejects duplicate PHPSESSID within a profile or identical seeds across profiles' {
		$original = $script:json
		$script:conf.profiles[2].cookies = $script:secondProfile.cookies.Replace($script:second,$script:original)
		foreach ($profile in @($script:profile, $script:secondProfile)) {
			(Invoke-FuhouseAttendance -Profiie $profile -Config $script:config -Embed (Initialize-DiscordEmbed)).Kind | Should -Be 'Failure'
		}
		$script:conf.profiles[2].cookies += "; phpsessid=$script:third"
		(Invoke-FuhouseAttendance -Profiie $script:profile -Config $script:config -Embed (Initialize-DiscordEmbed)).Kind | Should -Be 'Failure'
		$script:conf.profiles[2].cookies = 'dark=N; PHPSESSID=second-seed-123456789012 ; shunt=3'
		$script:profile.cookies += "; PHPSESSID=$script:third"
		(Invoke-FuhouseAttendance -Profiie $script:profile -Config $script:config -Embed (Initialize-DiscordEmbed)).Kind | Should -Be 'Failure'
		Should -Invoke Invoke-FuhouseRequest -Exactly 0
		[IO.File]::ReadAllText($script:path) | Should -BeExactly $original
	}
	It 'refuses replacement collision and rolls back when shared saving fails' {
		$script:scenario = 'collision'
		(Invoke-FuhouseAttendance -Profiie $script:profile -Config $script:config -Embed (Initialize-DiscordEmbed)).Kind | Should -Be 'PartialFailure'
		[IO.File]::ReadAllText($script:path) | Should -BeExactly $script:json
		$script:scenario = 'rotated'
		Mock Save-AnimeAttendanceConfig { throw 'synthetic write failure' }
		(Invoke-FuhouseAttendance -Profiie $script:profile -Config $script:config -Embed (Initialize-DiscordEmbed)).Kind | Should -Be 'PartialFailure'
		[IO.File]::ReadAllText($script:path) | Should -BeExactly $script:json
		Should -Invoke Save-AnimeAttendanceConfig -Exactly 1
		$script:profile.cookies | Should -BeExactly 'PHPSESSID=synthetic-seed-1234567890; lang=CN'
	}
	It 'coexists with real Skland device and Discord reuse writes in the same signing run (<Order>)' -TestCases @(@{Order='FuhouseFirst'},@{Order='SklandFirst'}) {
		param($Order)
		. "$PSScriptRoot/../src/019-skland-device.ps1"
		. "$PSScriptRoot/../src/020-skcommon.ps1"
		. "$PSScriptRoot/../src/022-skland.ps1"
		. "$PSScriptRoot/../src/991-sign.ps1"
		$fixture = '{"display":{"console":{"enabled":true,"redact":"always"},"discord":{"bots":[{"discord_name":"synthetic-bot","webhook_url":"https://example.invalid/discord","reuse_msg":true,"profiles":[0,1]}]}},"runtime":{"pause":false},"profiles":[{"platform":"fuhouse","cookies":"PHPSESSID=synthetic-seed-1234567890; lang=CN"},{"platform":"skland","token":"synthetic-skland-token","device":{"id":"old-device","seed":"old-seed"}}],"platforms":{"fuhouse":{"base_url":"https://boylove.cc","user_agent":"test"},"skland":{"lang":"en","user_agent":"test","games":[{"name":"synthetic","app_code":"synthetic","api_base":"https://example.invalid","origin_url":"https://example.invalid","referer_url":"https://example.invalid","platform":"3","vName":"1.0"}]}},"unknown":"keep"}'
		if ($Order -eq 'SklandFirst') {
			$ordered = $fixture | ConvertFrom-Json
			$ordered.profiles = @($ordered.profiles[1], $ordered.profiles[0])
			$fixture = $ordered | ConvertTo-Json -Depth 100
		}
		[IO.File]::WriteAllText($script:path, $fixture, [Text.UTF8Encoding]::new($false))
		Mock Invoke-SklandAttendance {
			Save-SklandProfileDeviceState -Profile $Profiie -Did 'new-synthetic-device' -Seed 'new-synthetic-seed' | Should -BeTrue
			$Embed.title = 'Synthetic Skland'
			return Complete-AttendanceProfileResult -Platform 'skland' -Items @(New-AttendanceItemResult -Kind 'Signed' -Identity 'synthetic')
		}
		Mock Invoke-RestMethod {
			if ($Method -eq 'Post' -and $Uri -like 'https://example.invalid/discord?wait=true') { return @{ id = '123456789012345678' } }
			throw 'Unexpected synthetic HTTP request'
		}
		Invoke-AnimeAttendance -ConfigPath $script:path
		$final = [IO.File]::ReadAllText($script:path) | ConvertFrom-Json
		$fuhouse = $final.profiles | Where-Object platform -eq 'fuhouse'
		$skland = $final.profiles | Where-Object platform -eq 'skland'
		$fuhouse.cookies | Should -BeExactly 'PHPSESSID=synthetic-next-1234567890; lang=CN'
		$skland.device.id | Should -BeExactly 'new-synthetic-device'
		$skland.device.seed | Should -BeExactly 'new-synthetic-seed'
		$skland.token | Should -BeExactly 'synthetic-skland-token'
		$final.display.discord.bots[0].reuse_msg | Should -BeExactly '123456789012345678'
		$final.unknown | Should -BeExactly 'keep'
	}

}
