# IA Local Privada (Ollama + Open WebUI)

Laboratorio local de IA 100% offline y aislado en red sobre Docker, optimizado para ejecución en CPU con **Qwen2.5 3B Instruct (Q4_K_M)** y **Open WebUI**.

## Arquitectura

```mermaid
flowchart LR
    User["Navegador (127.0.0.1:3000)"] --> WebUI["open-webui (OFFLINE_MODE=True)"]
    subgraph NetLocal ["red_webui_local (bridge)"]
        WebUI
    end
    subgraph NetAislada ["red_ia_aislada (internal: true)"]
        WebUI -->|"http://ollama:11434"| Ollama["ollama (llama-server CPU)"]
    end
    WebUI --- VolWebUI[("open_webui_data")]
    Ollama --- VolOllama[("ollama_data")]
```

- **Aislamiento estricto**: el contenedor `ollama` solo pertenece a `red_ia_aislada` (`internal: true`), sin acceso a Internet ni puertos expuestos al host.
- **Acceso restringido**: `open-webui` escucha únicamente en `127.0.0.1:3000`, con autenticación habilitada (`WEBUI_AUTH=True`) y modo offline (`OFFLINE_MODE=True`).
- **Optimizado para CPU**: contexto ajustado a `4096`, `OLLAMA_KEEP_ALIVE=15m` y `builtin_tools` desactivado por defecto en Open WebUI para evitar prompts de >10,000 tokens en modelos locales pequeños (ver [docs/diagnostico-y-correcciones.md](docs/diagnostico-y-correcciones.md)).

## Requisitos

- Windows 10/11 (con Docker Desktop en ejecución en sesión interactiva) o Linux con Docker Compose v2.
- Mínimo recomendado: 15 GB libres en disco y 6–8 GB de RAM disponibles para WSL2/Docker.
- Archivo del modelo descargado previamente en `modelos-cache/qwen2.5-3b-instruct-q4_k_m.gguf` (no incluido en el repositorio por tamaño).

## Despliegue Rápido

### Opción 1: Instalador automatizado en Windows (recomendado)

Configura WSL2 (`.wslconfig` adaptativo), Docker Desktop, stack aislado, descarga/importación offline del GGUF con `num_ctx 4096`, parche de `builtin_tools=false` en `webui.db` y prueba funcional `/api/chat`:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\Instalar-IA-Local.ps1"
```

### Opción 2: Despliegue manual con Docker Compose

1. **Coloca el modelo GGUF** en `modelos-cache/qwen2.5-3b-instruct-q4_k_m.gguf`.
2. **Levanta el stack**:
   ```powershell
   docker compose up -d
   ```
3. **Importa el modelo en Ollama de forma offline**:
   ```powershell
   .\scripts\importar-modelo.ps1
   ```
4. **Si reutilizas un volumen `open_webui_data` previo** (creado antes de fijar `DEFAULT_MODEL_METADATA`), aplica el parche sin borrar datos:
   ```powershell
   .\scripts\parchear-webui-db.ps1
   ```
5. **Audita el estado del laboratorio**:
   ```powershell
   .\scripts\auditar-lab.ps1
   ```
6. Abre [http://127.0.0.1:3000](http://127.0.0.1:3000) y selecciona `qwen2.5-local:latest`.

## Estructura del Repositorio

```text
ia-local-privada/
├── .gitignore
├── Instalar-IA-Local.ps1
├── README.md
├── docker-compose.yml
├── modelos-cache/
│   ├── .gitkeep
│   └── Modelfile
├── scripts/
│   ├── auditar-lab.ps1
│   ├── importar-modelo.ps1
│   ├── parchear-webui-db.ps1
│   └── lab.example.ps1
└── docs/
    ├── diagnostico-y-correcciones.md
    └── informe-tecnico-completo.md
```

## Publicar en GitHub

```powershell
# Opcion A: con GitHub CLI (publico o --private para privado)
gh auth login
gh repo create ia-local-privada --public --source=. --remote=origin --push

# Opcion B: con repositorio ya creado en https://github.com/new
git remote add origin https://github.com/<TU_USUARIO>/ia-local-privada.git
git push -u origin main
```

## Documentación Técnica

- [docs/informe-tecnico-completo.md](docs/informe-tecnico-completo.md): informe completo de arquitectura, inventario, diagnóstico raíz, correcciones, runbook reproducible para humanos/IA y guía de publicación en GitHub.
- [docs/diagnostico-y-correcciones.md](docs/diagnostico-y-correcciones.md): resumen ejecutivo del incidente de `builtin_tools` en Open WebUI v0.14.3 y métricas antes/después.
