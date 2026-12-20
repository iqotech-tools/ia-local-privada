# Informe Técnico Completo y Reproducible: Laboratorio Local de IA Privada (Ollama + Open WebUI)

Este informe documenta de forma completa la arquitectura desplegada, el inventario de componentes, el diagnóstico raíz con evidencia real de logs, las correcciones mínimas aplicadas, el runbook de replicación paso a paso (para humanos o agentes de IA) y el procedimiento seguro para publicarlo en GitHub.

---

## 1. Arquitectura y Especificaciones del Entorno

### 1.1 Topología de Red y Aislamiento

```mermaid
flowchart LR
    User["Usuario / Navegador (Host VM)"] -->|"HTTP 127.0.0.1:3000"| WebUI["Contenedor: open-webui (v0.14.3)"]
    subgraph NetLocal ["Red: red_webui_local (bridge)"]
        WebUI
    end
    subgraph NetAislada ["Red: red_ia_aislada (bridge, internal: true)"]
        WebUI -->|"HTTP http://ollama:11434"| Ollama["Contenedor: ollama (llama-server CPU)"]
    end
    WebUI --- VolWebUI[("Volumen: open_webui_data")]
    Ollama --- VolOllama[("Volumen: ollama_data")]
```

- **Aislamiento de inferencia**: `ollama` está conectado **únicamente** a `red_ia_aislada` (`internal: true`), sin salida a Internet y sin puertos publicados hacia el host.
- **Superficie mínima en la interfaz**: `open-webui` escucha solo en `127.0.0.1:3000->8080/tcp`, con autenticación obligatoria (`WEBUI_AUTH=True`), sin búsqueda web (`ENABLE_RAG_WEB_SEARCH=False`), sin compartición comunitaria (`ENABLE_COMMUNITY_SHARING=False`) y en modo desconectado (`OFFLINE_MODE=True`).

### 1.2 Inventario Técnico Verificado

| Componente | Especificación |
| :--- | :--- |
| **Sistema operativo VM** | Windows 11 (gestión remota opcional vía OpenSSH Server) |
| **CPU** | AMD Ryzen 5 5500U (12 hilos lógicos en Windows; 4 hilos asignados a `llama-server` en WSL2/Docker con AVX2/FMA/F16C) |
| **Memoria** | ~6 GB RAM en VM (~7.76 GiB visibles en contenedor Linux / WSL2) |
| **Almacenamiento `C:`** | > 37 GB libres (regla de seguridad: detenerse antes de aplicar cambios si hay < 15 GB libres o errores `SIGBUS`) |
| **Motor de contenedores** | Docker Desktop `4.103.0` (backend WSL2 `docker-desktop`, endpoint `npipe:////./pipe/dockerDesktopLinuxEngine`) |
| **Imagen Ollama** | `ollama/ollama:latest` (`llama-server` CPU `libggml-cpu-haswell.so`, `mmap` desactivado por defecto en CPU) |
| **Imagen Open WebUI** | `ghcr.io/open-webui/open-webui:main` (`v0.14.3`, commit `8f8ff29b4c6e869049ccc915b2d73ab5ff3f03d4`) |
| **Modelo LLM local** | `qwen2.5-local:latest` — GGUF V3 `qwen2.5-3b-instruct-q4_k_m.gguf` (3.4B, Q4_K_M, `2.1 GB`, `sha256:626b4a6678b86442240e33df819e00132d3ba7dddfe1cdc4fbb18e0a9615c62d`) |
| **Modelo Embeddings local** | `sentence-transformers/all-MiniLM-L6-v2` (en caché local dentro de `open_webui_data`) |
| **Volúmenes Docker** | `ollama_data` y `open_webui_data` (nunca eliminar durante mantenimiento) |

---

## 2. Diagnóstico del Incidente y Correcciones Aplicadas

### 2.1 Síntoma Original
- `docker exec ollama ollama run qwen2.5-local "Que eres?"` respondía correctamente en ~7.4 s (`33` tokens de prompt).
- Desde **Open WebUI**, la misma consulta quedaba bloqueada durante minutos y terminaba con **HTTP 500** o cancelación sin respuesta.

### 2.2 Verificaciones Previas de Seguridad
- Espacio libre en `C:`: **37.72 GB libres** (cumple > 15 GB).
- Errores `SIGBUS`: **0 coincidencias** en los logs completos de `ollama` y `open-webui`.
- Red de `ollama`: conectado exclusivamente a `*_red_ia_aislada`.

### 2.3 Causas Raíz Comprobadas en Logs

1. **Inyección masiva de `builtin_tools` en Open WebUI v0.14.3 (`10,992 tokens` por mensaje)**:
   - En `/app/backend/open_webui/utils/middleware.py:2473`, Open WebUI evalúa:
     ```python
     use_builtin_tools = model_capabilities.get('builtin_tools', True) and (
         is_note_chat
         or (bool(metadata.get('session_id')) and metadata.get('params', {}).get('function_calling') != 'legacy')
     )
     ```
   - Por defecto `builtin_tools` es `True`, inyectando todos los esquemas JSON de herramientas integradas (notas, memoria, conocimiento, calendario, *code interpreter*, canvas, etc.) en cada `POST /api/chat`.
   - `qwen2.5-local` emplea `gguf_chat_template` (`chat_template="[tools completion]"`), por lo que Ollama serializaba todos esos esquemas dentro del bloque `<|im_start|>system`.
   - **Evidencia real en logs de `ollama` (`task 22`)**: un mensaje simple desde Open WebUI llegó como **`task.n_tokens = 10992`**. En CPU (`22–29 tok/s` de *prefill*), evaluar ese prompt tardó **450 s (7 min 30 s)** antes del primer token, cerrando con `[GIN] 500 | 7m30s | POST "/api/chat"`. En cambio, `ollama run` llama a `/api/generate` sin `tools` y procesa solo **33 tokens**.

2. **Contexto sobredimensionado para CPU y descargas frecuentes de RAM**:
   - `docker-compose.yml` tenía `OLLAMA_CONTEXT_LENGTH=16384`, mientras el modelo tenía `PARAMETER num_ctx 8192` (y `modelos-cache/Modelfile` no incluía `num_ctx`).
   - Con `OLLAMA_KEEP_ALIVE` por defecto (`5m`) y `OLLAMA_NUM_PARALLEL=1`, el modelo se descargaba tras 5 minutos de inactividad y las peticiones concurrentes de chat + `generate_title` provocaron `timed out waiting for llama-server to start -` (`HTTP 500`, `9m10s`).

3. **Nota operativa sobre Docker Desktop en Windows vía SSH**:
   - Docker Desktop no puede iniciarse desde una sesión SSH no interactiva (Sesión 0) porque su *Secrets Engine* requiere una sesión interactiva de escritorio (`logon session does not exist or there is no credential set associated with this logon session`). Debe arrancarse desde la sesión interactiva/RDP de Windows.

### 2.4 Cambios Mínimos Aplicados (Antes vs. Después)

| Elemento | Antes | Después | Motivo |
| :--- | :--- | :--- | :--- |
| `docker-compose.yml` → `ollama` | `OLLAMA_CONTEXT_LENGTH=16384` (sin `KEEP_ALIVE`) | `OLLAMA_CONTEXT_LENGTH=4096` y `OLLAMA_KEEP_ALIVE=15m` | Reduce KV-cache en RAM, acelera carga en CPU y evita recargas cada 5 min |
| `docker-compose.yml` → `open-webui` | Sin `DEFAULT_MODEL_METADATA` | `'DEFAULT_MODEL_METADATA={"capabilities":{"builtin_tools":false}}'` | Garantiza el ajuste correcto en despliegues nuevos |
| `webui.db` (`config.models.default_metadata`) | `{}` | `{"capabilities": {"builtin_tools": false}}` | Desactiva la inyección de ~10.9k tokens en volúmenes existentes sin borrar datos |
| `modelos-cache/Modelfile` y `qwen2.5-local` | `num_ctx 8192` en Ollama; `Modelfile` sin `num_ctx` | `PARAMETER num_ctx 4096` (reutilizando la capa GGUF existente) | Alinea el contexto activo (`ollama ps` → `CONTEXT 4096`) conservando `gguf_chat_template` |

### 2.5 Resultados Verificados Post-Corrección

- **Prueba `/api/chat` (`"Que eres?"`) desde `open-webui` → `ollama` en frío**:
  - `prompt_tokens`: bajó de **`10,992`** a **`33`** (-99.7%).
  - Tiempo total (incluyendo carga en frío): **`18.88 s`** (antes > 450 s + HTTP 500).
  - Tiempo en caliente (`ollama run`): **< 4 s**.
- **Auditoría final (`scripts/auditar-lab.ps1`)**:
  - `open-webui`: `Up (healthy)` en `127.0.0.1:3000->8080/tcp`, sin errores `HTTP 500` ni `SIGBUS`.
  - `ollama`: `Up`, conectado exclusivamente a `*_red_ia_aislada`.
  - `ollama ps`: `qwen2.5-local:latest` | `2.3 GB` | `100% CPU` | **`CONTEXT: 4096`** | `RUNNER: llamacpp` | `UNTIL: ~15 min`.
  - Volúmenes preservados: `ollama_data` y `open_webui_data`.

---

## 3. Runbook de Replicación (Para Humanos o Agentes de IA)

1. **Requisitos previos**:
   - Docker Desktop ejecutándose en sesión interactiva de Windows (o Docker Engine en Linux).
   - Descargar `qwen2.5-3b-instruct-q4_k_m.gguf` en `modelos-cache/`.
2. **Levantar el stack**:
   ```powershell
   docker compose up -d
   ```
3. **Importar el modelo GGUF offline** (sin abrir Internet a `ollama`):
   ```powershell
   .\scripts\importar-modelo.ps1
   ```
4. **Si existía un volumen `open_webui_data` previo** con `models.default_metadata = {}`:
   ```powershell
   .\scripts\parchear-webui-db.ps1
   ```
5. **Auditar el entorno**:
   ```powershell
   .\scripts\auditar-lab.ps1
   ```
6. **Criterios de validación**:
   - Disco `C:` ≥ 15 GB libres.
   - `ollama` únicamente en `*_red_ia_aislada`.
   - `open-webui` en estado `(healthy)` sin errores `HTTP 500` ni `SIGBUS`.
   - `ollama ps` muestra `CONTEXT 4096` tras la primera petición.
   - Respuesta desde `http://127.0.0.1:3000` a `"Que eres?"` en pocos segundos.

---

## 4. Guía Segura de Publicación en GitHub

### 4.1 Qué NO subir nunca
- Modelos binarios (`*.gguf`, `*.bin`, `*.safetensors`).
- Bases de datos y secretos (`webui.db`, `.webui_secret_key`, `.env`).
- Claves privadas SSH (`id_*`, `*.pem`, `*.key`, `*.ppk`) ni scripts con IPs/usuarios reales (`scripts/lab.ps1`).

### 4.2 Verificación pre-push y publicación

```powershell
# Comprobar archivos versionados y tamaño
git ls-files | ForEach-Object { Get-Item $_ } | Select-Object Name, Length

# Verificar ausencia de claves o datos personales
git grep -n -E "BEGIN OPENSSH|id_lab_vm|192\.168\."

# Publicar con GitHub CLI (usa --private si prefieres repositorio privado)
gh auth login
gh repo create ia-local-privada --public --source=. --remote=origin --push

# O con Git clásico tras crear el repositorio vacío en https://github.com/new
git remote add origin https://github.com/<TU_USUARIO>/ia-local-privada.git
git push -u origin main
```
