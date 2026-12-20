<#
.SYNOPSIS
    Aplica builtin_tools=false en una base de datos webui.db ya existente sin borrar el volumen open_webui_data.
#>
$ErrorActionPreference = "Stop"

$py = @'
import sqlite3, json, time
c = sqlite3.connect('/app/backend/data/webui.db')
cols = [r[1] for r in c.execute('PRAGMA table_info(config)')]
kcol, vcol = cols[0], cols[1]
tcol = cols[2] if len(cols) > 2 else None
new_val = json.dumps({"capabilities": {"builtin_tools": False}})
if tcol:
    c.execute(f'UPDATE config SET {vcol}=?, {tcol}=? WHERE {kcol}=?', (new_val, int(time.time()), 'models.default_metadata'))
else:
    c.execute(f'UPDATE config SET {vcol}=? WHERE {kcol}=?', (new_val, 'models.default_metadata'))
c.commit()
print('UPDATED:', list(c.execute(f'SELECT * FROM config WHERE {kcol}=?', ('models.default_metadata',))))
'@

$b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($py))
docker exec open-webui python3 -c "import base64; exec(base64.b64decode('$b64').decode())"
docker compose restart open-webui
