BeforeAll {
	. "$PSScriptRoot/../src/000-common.ps1"
	. "$PSScriptRoot/../src/001-discord.ps1"
	. "$PSScriptRoot/../src/002-outcome.ps1"
}

Describe 'HoYoLAB returns typed check-in results' {
	BeforeAll {
		. "$PSScriptRoot/../src/011-hoyolab.ps1"
	}
	BeforeEach {
		$script:hoyoProfile = [pscustomobject]@{ lang = 'en-us'; ltoken = ('a' * 40); ltuid = '12345' }
		$script:hoyoConfig = [pscustomobject]@{
			lang = 'en-us'
			user_agent = 'test'
			discord_text = [pscustomobject]@{ need_captcha = 'Captcha required' }
			games = @([pscustomobject]@{
				name = 'Synthetic game'
				api_base = 'https://example.invalid'
				origin_url = 'https://example.invalid'
				referer_url = 'https://example.invalid/'
				game_id = 'test-game'
				act_id = 'test-act'
			})
		}
		Mock Get-HoyolabAccountInfo { @{ Success = $true; DisplayName = 'Example' } }
		Mock Invoke-RestMethod {
			if ($Uri -like '*/info?*') { return [pscustomobject]@{ retcode = 0; data = [pscustomobject]@{ sign_cnt_missed = 0; is_sign = $false; total_sign_day = 1; today = 'Today' } } }
			if ($Uri -like '*/sign?*') { return [pscustomobject]@{ retcode = 1999; message = 'Synthetic check-in rejection' } }
			throw 'Unexpected synthetic request'
		}
	}

	It 'skips a never-created game character without POST or failure notification' {
		$embed = Initialize-DiscordEmbed
		Mock Invoke-RestMethod {
			if ($Uri -like '*/info?*') { return [pscustomobject]@{ retcode = -10002; message = 'No character created'; data = $null } }
			throw 'POST and reward endpoints must not be called for an absent character'
		}

		$r = Invoke-HoyolabCheckin -Profiie $script:hoyoProfile -Config $script:hoyoConfig -Embed $embed -IsReusing $false
		$r.Kind | Should -Be 'Skipped'
		$r.Items | Should -HaveCount 1
		$r.Items[0].Kind | Should -Be 'Skipped'
		$r.Items[0].Reason | Should -Be 'NoGameCharacter'
		Test-AttendanceProfileResult -Result $r | Should -BeTrue
		Test-AttendanceRequiresPing -Result $r | Should -BeFalse
		Complete-AttendanceEmbed -Result $r -Embed $embed | Out-Null
		@($embed.fields).Count | Should -Be 0
		Should -Invoke Invoke-RestMethod -Times 0 -Exactly -ParameterFilter { $Method -eq 'Post' }
	}

	It 'shows original reward, sign-in day and count for AlreadySigned without POST, including reused embeds' {
		$script:hoyoConfig.discord_text | Add-Member -NotePropertyName total_sign_day -NotePropertyValue 'Days' -Force
		$script:hoyoConfig.discord_text | Add-Member -NotePropertyName total_sign_day_unit -NotePropertyValue 'd' -Force
		$script:hoyoConfig.discord_text | Add-Member -NotePropertyName reward -NotePropertyValue 'Award' -Force
		Mock Invoke-RestMethod {
			if ($Uri -like '*/info?*') { return [pscustomobject]@{ retcode = 0; data = [pscustomobject]@{ is_sign = $true; total_sign_day = 2; today = 'Synthetic day' } } }
			if ($Uri -like '*/home?*') { return [pscustomobject]@{ retcode = 0; data = [pscustomobject]@{ awards = @(@{name='Old reward';cnt=2},@{name='Current reward';cnt=5}) } } }
			throw 'No POST should occur when info confirms signed'
		}
		$embed = Initialize-DiscordEmbed
		$r = Invoke-HoyolabCheckin -Profiie $script:hoyoProfile -Config $script:hoyoConfig -Embed $embed -IsReusing $true
		$r.Kind | Should -Be 'Success'
		$r.Items[0].Kind | Should -Be 'AlreadySigned'
		Test-AttendanceRequiresPing -Result $r | Should -BeFalse
		$embed.fields | Should -HaveCount 1
		$embed.fields[0].value | Should -Be ("Synthetic day" + [char]10 + '**Days**' + [char]10 + '2d' + [char]10 + '**Award**' + [char]10 + 'Current reward x5')
		$embed.fields[0].minimal | Should -Be ("Synthetic day (2)" + [char]10 + 'Current reward x5')
		Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter { $Uri -like '*/home?*' }
		Should -Invoke Invoke-RestMethod -Times 0 -Exactly -ParameterFilter { $Method -eq 'Post' }
	}
}

Describe 'Attendance entrypoint propagates validated profile failures after processing the run' {
	BeforeAll {
		. "$PSScriptRoot/../src/012-fuhouse.ps1"
		. "$PSScriptRoot/../src/991-sign.ps1"
	}
	BeforeEach {
		$script:notice = $null
		Mock Invoke-FuhouseAttendance {
			return New-AttendanceProfileFailure -Platform 'fuhouse' -Reason 'ProfileEvidenceMissing' -Message 'Fuhouse profile identity could not be verified'
		}
		Mock Send-DiscordNotification {
			$script:notice = [pscustomobject]@{ NeedPing = $NeedPing; Embeds = @($Embeds) }
		}
	}

	It 'signals the recorded Fuhouse profile evidence failure after Discord delivery' {
		$config = @{
			display = @{ console = $false; discord = @{ bots = @(@{
				discord_name = 'test bot'; webhook_url = 'https://discord.invalid/webhook'
				reuse_msg = $false; profiles = @(0); ping = @{ user = @('12345') }
			}) } }
			profiles = @(@{ platform = 'fuhouse'; console_name = 'Fuhouse profile'; cookies = 'synthetic' })
			platforms = @{ fuhouse = @{} }
			runtime = @{ pause = $false }
		}
		$path = Join-Path $TestDrive 'fuhouse-profile-evidence-failure.json'
		$config | ConvertTo-Json -Depth 15 | Set-Content -LiteralPath $path -Encoding UTF8

		{ Invoke-AnimeAttendance -ConfigPath $path | Out-Null } | Should -Throw '*profile #0 (fuhouse): Failure*'
		$script:notice | Should -Not -BeNullOrEmpty
		$script:notice.NeedPing | Should -BeTrue
		$script:notice.Embeds.Count | Should -Be 1
	}
}
