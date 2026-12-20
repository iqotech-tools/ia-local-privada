param(
    [string]$ModelName = "qwen2.5-local",
    [string]$GgufFile = "qwen2.5-3b-instruct-q4_k_m.gguf"
)

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
$cacheDir = Join-Path $repoRoot "modelos-cache"
$ggufPath = Join-Path $cacheDir $GgufFile
$modelfilePath = Join-Path $cacheDir "Modelfile"

if (-not (Test-Path $ggufPath)) {
    throw "No se encontro el archivo GGUF en: $ggufPath. Descargalo previamente en modelos-cache/."
}
if (-not (Test-Path $modelfilePath)) {
    throw "No se encontro el Modelfile en: $modelfilePath."
}

Write-Host "Copiando GGUF y Modelfile al contenedor ollama (modo offline)..."
docker exec ollama mkdir -p /models
docker cp $ggufPath ollama:/models/
docker cp $modelfilePath ollama:/models/

Write-Host "Creando modelo '$ModelName' en Ollama..."
docker exec ollama ollama create $ModelName -f /models/Modelfile

Write-Host "Limpiando archivos temporales dentro del contenedor..."
docker exec ollama rm -rf /models

Write-Host "=== VERIFICACION ==="
docker exec ollama ollama list
docker exec ollama ollama show $ModelName
