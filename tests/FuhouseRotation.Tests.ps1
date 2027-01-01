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

}
