# Diagnóstico Técnico y Correcciones Aplicadas

Este documento registra el análisis raíz del incidente donde `ollama run` respondía correctamente por CLI en CPU, pero Open WebUI dejaba de responder y devolvía `HTTP 500`, junto con el conjunto mínimo de cambios que resolvió el problema sin pérdida de datos ni volúmenes.

---

## 1. Entorno de Referencia

- **SO / Runtime**: VM Windows 11 + Docker Desktop (backend WSL2).
- **Cómputo**: CPU x86_64 con AVX2/FMA/F16C (`n_threads = 4` asignados a `llama-server`, sin GPU dedicada), ~6 GB RAM en VM.
- **Servicios**:
  - `ollama/ollama:latest` (aislado exclusivamente en red interna `red_ia_aislada` con `internal: true`).
  - `ghcr.io/open-webui/open-webui:main` (`v0.14.3`, `OFFLINE_MODE=True`, expuesto solo en `127.0.0.1:3000`).
- **Modelo**: `qwen2.5-local:latest` importado desde `qwen2.5-3b-instruct-q4_k_m.gguf` (3.4B, Q4_K_M, `2.1 GB`).

---

## 2. Síntoma y Verificaciones Previas de Seguridad

- **CLI**: `docker exec ollama ollama run qwen2.5-local "Que eres?"` respondía en ~7.4 s (`33` tokens de prompt).
- **Web**: Open WebUI quedaba colgado minutos y devolvía `HTTP 500` o cancelación de chat.
- **Verificaciones previas**:
  - Espacio libre en `C:`: > 37 GB (muy por encima del umbral mínimo de 15 GB).
  - Errores `SIGBUS`: **0 ocurrencias** en los logs de `ollama` y `open-webui`.
  - Aislamiento de red: `ollama` conectado únicamente a `*_red_ia_aislada`.

---

## 3. Causas Raíz Identificadas en Logs

### 3.1 Inyección masiva de `builtin_tools` en Open WebUI v0.14.3 (`10,992 tokens` por mensaje)
- En `/app/backend/open_webui/utils/middleware.py`, Open WebUI habilita por defecto `builtin_tools = True` cuando `function_calling != 'legacy'`, adjuntando en cada `POST /api/chat` todos los esquemas JSON de herramientas integradas (notas, memoria, conocimiento, calendario, *code interpreter*, canvas, etc.).
- Al utilizar `gguf_chat_template` de Qwen2.5 (`chat_template="[tools completion]"`), Ollama renderizaba todos esos esquemas dentro del prompt de sistema.
- **Evidencia en logs de `ollama`**:
  - Un mensaje breve desde Open WebUI llegó como `task.n_tokens = 10992`.
  - En CPU (~22–29 tok/s de *prefill*), solo evaluar ese prompt tomó **450 s (7 min 30 s)** antes del primer token, cerrando con `[GIN] 500 | 7m30s | POST "/api/chat"`.
  - En contraste, `ollama run` llama a `/api/generate` sin `tools` y procesa solo `33` tokens.

### 3.2 Contexto sobredimensionado en CPU y recargas en frío
- `docker-compose.yml` tenía `OLLAMA_CONTEXT_LENGTH=16384` y el modelo tenía `PARAMETER num_ctx 8192` (sin `num_ctx` en `modelos-cache/Modelfile`).
- Con `OLLAMA_KEEP_ALIVE` por defecto (`5m`) y `OLLAMA_NUM_PARALLEL=1`, el modelo se descargaba de RAM y las peticiones concurrentes (chat principal + `generate_title`) provocaban `timed out waiting for llama-server to start -` (`HTTP 500`, `9m10s`).

### 3.3 Restricción de Docker Desktop en sesiones SSH no interactivas (Windows)
- Docker Desktop requiere una sesión interactiva de escritorio (RDP/consola) para su *Secrets Engine*. Intentar arrancarlo desde SSH (Sesión 0) falla con `logon session does not exist or there is no credential set associated with this logon session`.

---

## 4. Correcciones Mínimas Aplicadas

| Componente | Antes | Después | Efecto |
| :--- | :--- | :--- | :--- |
| `docker-compose.yml` (`ollama`) | `OLLAMA_CONTEXT_LENGTH=16384` | `OLLAMA_CONTEXT_LENGTH=4096` + `OLLAMA_KEEP_ALIVE=15m` | Menor KV-cache en RAM, carga más rápida en CPU y menor frecuencia de descargas |
| `docker-compose.yml` (`open-webui`) | Sin `DEFAULT_MODEL_METADATA` | `'DEFAULT_MODEL_METADATA={"capabilities":{"builtin_tools":false}}'` | Evita la inyección de `builtin_tools` en despliegues limpios |
| `webui.db` (`config.models.default_metadata`) | `{}` | `{"capabilities": {"builtin_tools": false}}` | Aplica el cambio a volúmenes existentes sin borrar `open_webui_data` |
| `modelos-cache/Modelfile` y `qwen2.5-local` | `num_ctx 8192` / sin `num_ctx` en disco | `PARAMETER num_ctx 4096` | Alinea el contexto activo (`ollama ps` → `CONTEXT 4096`) manteniendo `gguf_chat_template` |

---

## 5. Resultados Verificados Post-Corrección

- **Prueba `/api/chat` (`"Que eres?"`) desde `open-webui` → `ollama`**:
  - `prompt_tokens`: bajó de **`10,992`** a **`33`** (-99.7%).
  - Tiempo en frío (incluyendo carga del modelo): **`18.88 s`** (antes > 450 s + HTTP 500).
  - Tiempo en caliente: **< 4 s**.
- **Estado final**:
  - `open-webui`: `Up (healthy)`, sin errores `HTTP 500` ni excepciones.
  - `ollama`: `Up`, exclusivamente en `*_red_ia_aislada`.
  - `ollama ps`: `qwen2.5-local:latest` | `2.3 GB` | `100% CPU` | `CONTEXT: 4096` | `UNTIL: ~15 min`.
  - Volúmenes `ollama_data` y `open_webui_data` preservados íntegramente.
