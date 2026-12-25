#Requires -Version 7.3
[CmdletBinding()]
param([switch] $Submit)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$publisher = 'Riyoway'
$upstream = 'microsoft/winget-pkgs'
$fork = "repos/$publisher/winget-pkgs"
$package = 'Tiree.Tiree'
$release = gh api repos/tiree-app/releases/releases/latest | ConvertFrom-Json
if ($release.draft -or $release.prerelease -or $release.tag_name -cnotmatch '^v([0-9]+\.[0-9]+\.[0-9]+)$') {
    throw 'Expected a published stable release.'
}
$version = $Matches[1]
$branch = "tiree-$version"
$path = "manifests/t/Tiree/Tiree/$version"
$links = "https://github.com/tiree-app/releases/releases/download/v$version"
$values = @{
    version = $version
    date = ([datetimeoffset]$release.published_at).UtcDateTime.ToString('yyyy-MM-dd')
}
foreach ($arch in 'x64','arm64') {
    $name = "Tiree-win-$arch-Velopack.exe"
    $asset = @($release.assets | Where-Object name -CEQ $name)
    if ($asset.Count -ne 1 -or $asset[0].state -ne 'uploaded' -or $asset[0].size -le 0 -or
        $asset[0].browser_download_url -cne "$links/$name" -or
        $asset[0].digest -notmatch '^sha256:([0-9a-f]{64})$') {
        throw "Missing or invalid release asset $name."
    }
    $values[$arch] = $Matches[1].ToUpperInvariant()
}

$dir = Join-Path $env:RUNNER_TEMP $path
New-Item -Path $dir -ItemType Directory -Force | Out-Null
$entries = foreach ($name in "$package.yaml","$package.installer.yaml","$package.locale.en-US.yaml") {
    $yaml = Get-Content -Raw -LiteralPath "$PSScriptRoot/$name.in"
    foreach ($item in $values.GetEnumerator()) {
        $yaml = $yaml.Replace('{' + $item.Key + '}', $item.Value)
    }
    $yaml = $yaml.ReplaceLineEndings("`n")
    [IO.File]::WriteAllText((Join-Path $dir $name), $yaml)
    @{path="$path/$name"; mode='100644'; type='blob'; content=$yaml}
}
winget validate --manifest $dir --disable-interactivity
Write-Output "Validated $package $version for x64 and ARM64."
if (!$Submit) { return }

if ((gh api user --jq .login) -ne $publisher) { throw "WINGET_TOKEN must belong to $publisher." }
$prior = gh api "repos/$upstream/pulls?state=all&head=$publisher`:$branch" | ConvertFrom-Json
if ($prior) {
    Write-Output "Already submitted $($prior[0].html_url)"
    return
}
$open = gh search prs "$package $version in:title" --repo $upstream --state open --json title,url | ConvertFrom-Json
$matching = $open | Where-Object { $_.title -match "\bTiree\.Tiree\b.*\b$([regex]::Escape($version))\b" }
if ($matching) {
    Write-Output "Already under review $($matching[0].url)"
    return
}

$query = @'
query($path: String!, $branch: String!) {
  repository(owner:"microsoft", name:"winget-pkgs") {
    defaultBranchRef { target { oid ... on Commit { tree { oid } } } }
    existing: object(expression:$path) { oid }
    package: object(expression:"master:manifests/t/Tiree/Tiree") { oid }
  }
  fork: repository(owner:"Riyoway", name:"winget-pkgs") { ref(qualifiedName:$branch) { target { oid } } }
}
'@
$data = (gh api graphql -f "query=$query" -f "path=master:$path" -f "branch=refs/heads/$branch" | ConvertFrom-Json).data
if ($data.repository.existing) { Write-Output "Already in the catalog: $version"; return }
$kind = if ($data.repository.package) { 'New version' } else { 'New package' }
$title = "$kind`: $package version $version"
if ($data.fork.ref) {
    # A retry may resume a branch created before a failed PR request.
    $sha = $data.fork.ref.target.oid
    $diff = gh api "repos/$upstream/compare/master...$publisher`:$branch" | ConvertFrom-Json
    if ($diff.ahead_by -ne 1 -or $diff.files.Count -ne 3) { throw "Unexpected changes on $branch." }
    foreach ($entry in $entries) {
        $blob = gh api "$fork/contents/$($entry.path)?ref=$sha" --jq .content
        $actual = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($blob -join '')))
        if ($actual -cne $entry.content) { throw "Unexpected file on $branch." }
    }
} else {
    $base = $data.repository.defaultBranchRef.target
    $tree = @{base_tree=$base.tree.oid; tree=$entries} | ConvertTo-Json -Depth 5 |
        gh api -X POST "$fork/git/trees" --input - --jq .sha
    $sha = @{message=$title; tree=$tree; parents=@($base.oid)} | ConvertTo-Json |
        gh api -X POST "$fork/git/commits" --input - --jq .sha
    gh api -X POST "$fork/git/refs" -f "ref=refs/heads/$branch" -f "sha=$sha" --silent
}
$body = @"
Submit Tiree $version for Windows x64 and ARM64. Both per-user Velopack installers support --silent.
WinGet validated the manifest. The SHA-256 digests come from the publisher's GitHub release.

https://github.com/tiree-app/releases/releases/tag/v$version
"@
@{title=$title; head="$publisher`:$branch"; base='master'; body=$body} |
    ConvertTo-Json | gh api -X POST "repos/$upstream/pulls" --input - --jq .html_url
