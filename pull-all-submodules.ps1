Write-Host "Updating all submodules from their configured remote branches..."
git submodule update --init --remote --recursive
if ($LASTEXITCODE -ne 0) {
    exit $LASTEXITCODE
}