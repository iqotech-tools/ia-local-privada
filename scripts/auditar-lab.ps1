$ErrorActionPreference = "Continue"
Write-Host "=== DISCO C: ==="
Get-PSDrive C | Select-Object Used,Free
Write-Host "=== CONTENEDORES ==="
docker ps -a --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
Write-Host "=== REDES OLLAMA ==="
docker inspect ollama --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}'
Write-Host "=== MODELOS Y CONTEXTO ==="
docker exec ollama ollama list
docker exec ollama ollama ps
Write-Host "=== LOGS WEBUI (ULTIMAS 30) ==="
docker logs --tail 30 open-webui
