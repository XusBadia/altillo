# Proveedores de uso de IA

Altillo consulta directamente los servicios de cada proveedor. No necesita una instalación de OpenUsage ni de ai-limits, ni lee sus datos o APIs. Parte de los mappers y reglas se adaptó de [OpenUsage](https://github.com/robinebers/openusage) (MIT, © 2026 Robin Ebers); el JSON-RPC histórico de Codex procede de [ai-limits](https://github.com/XusBadia/ai-limits). La procedencia y las licencias se conservan en [ThirdPartyNotices](../ThirdPartyNotices/README.md).

La revisión de cambios es **manual**, cuando Xus lo solicite. No hay workflow programado, manifiesto de seguimiento ni creación automática de issues. Las referencias de este documento permiten revisar los contratos y mantener la atribución del código adaptado.

## Alcance

Uso de IA muestra cuotas comunicadas por el proveedor, fechas de reinicio y antigüedad de la lectura. No convierte gasto en cuota ni muestra saldos monetarios, tokens o predicciones. OpenRouter está fuera del catálogo por ofrecer únicamente gasto/créditos. Una respuesta ausente o malformada no equivale a cero; los fallos conservan las últimas cifras junto con su fecha y problema.

## Conexión en Ajustes

Los interruptores activan el seguimiento del uso; no inician ni cierran sesiones. Un proveedor apagado
muestra «Seguimiento desactivado», aunque todavía no tenga datos o conserve un error anterior.

Grok y Copilot ofrecen «Cómo conectar…» tanto en la lista de herramientas detectadas como en
la de herramientas sin configurar. La ayuda se despliega en el mismo panel:

- **Grok:** instalar la CLI, ejecutar `grok login` y completar el inicio de sesión en el navegador. El comando
  puede copiarse desde Ajustes. Una sesión en grok.com por sí sola no configura la CLI.
- **Copilot:** iniciar sesión en el editor o ejecutar `gh auth login` con la cuenta que tiene Copilot.

Después de iniciar sesión, activar el seguimiento y pulsar «Comprobar de nuevo». Estas acciones no crean
una sesión propia de Altillo ni renuevan los tokens de las herramientas.

Una conexión OAuth propia de GitHub requiere una app registrada y verificar que su token permita consultar
las cuotas de Copilot; un login genérico no garantiza ese acceso. Referencia:
[Authorizing OAuth apps](https://docs.github.com/en/apps/oauth-apps/building-oauth-apps/authorizing-oauth-apps).
Para Grok, este cambio conserva las fuentes de sesión que ya soporta su collector.

## Claude, Codex, Antigravity y Muse Code: cuentas de Altillo

Desde Ajustes › Secciones › Uso de IA se conectan cuentas gestionadas por Altillo:

| Proveedor | Credenciales y peticiones |
|---|---|
| Claude | OAuth con PKCE y scope `user:profile`. Autoriza en `claude.ai`, canjea y renueva en `platform.claude.com`; perfil y cuota en `api.anthropic.com/api/oauth/profile` y `/api/oauth/usage`. En planes Ultra (`five_hour: null`) no se sintetiza una ventana de sesión. |
| Codex / ChatGPT | OAuth con PKCE y scopes `openid profile email offline_access` en `auth.openai.com`. Cuota en `chatgpt.com/backend-api/wham/usage`, con bearer, `ChatGPT-Account-Id` y fallback a cabeceras `x-codex-*-used-percent`. Planes actuales: `Pro 100`, `Pro 200`, `Pro 500`, `Business Premium`. Callback local en puerto 1455. |
| Antigravity | CLI oficial **`agy` ≥ 1.5.22** en un perfil privado bajo `~/Library/Application Support/Altillo/Antigravity/<uuid>` (`AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`, `AGY_CLI_DISABLE_AUTO_UPDATE=true`), sin leer Keychain ajeno ni llamar al `language_server` interno ni a Cloud Code. Conecta mediante `agy acp --login --disable-telemetry` (pegando el código de Google) y consulta **`agy usage --json` solo en refresco manual** (nunca en el bucle automático de 5 min, siguiendo `google-antigravity/antigravity-cli#2053`). Buckets: `gemini-5h`, `gemini-weekly`, `gemini-argon-wtu-weekly`, `3p-5h` (*Other 5h*) y `3p-weekly` (*Other week*). |
| Muse Code | Device code OIDC de Meta (`auth.meta.com/oidc/device/*`, `client_id` público de Muse CLI, sin scopes) guardado en el Keychain de Altillo. Consulta `POST api.meta.ai/muse-code/key` descartando la Model API key del cuerpo y conservando solo `is_subs_active`, plan y `subs_usage` (sesión 5 h y semanal). |

La revisión manual de estos contratos usa [OpenUsage v0.8.2-beta.4](https://github.com/robinebers/openusage/releases/tag/v0.8.2-beta.4), commit `487ab2dfb5` (8 diciembre 2026): Antigravity CLI (`#1751`, `#1767`, `#1778`, `#1787`), Cursor → Grok Build y cuentas unificadas `isMerged` (`#1693`, `#1763`), Muse Code (`#1577`), Ollama (`#1689`), Z.ai 401 en cuerpo 200 (`#1543`), alertas rolling (`#1660`), Devin proto3 cero omitido y OpenCode placeholder reset. Véase [diseño, privacidad y validación](usage-accounts.md).

## Otros proveedores

Grok Build (antes Cursor; `id` persistido `cursor`), GitHub Copilot, Grok, Z.ai, Devin, OpenCode y Ollama mantienen sus fuentes locales actuales: sesión del editor/CLI o clave API del proveedor (`~/.config/ollama/key.json` / `OLLAMA_API_KEY` para Ollama). Altillo las lee sin renovarlas ni sobrescribirlas. Cada collector presenta una pista de configuración.

La clasificación de errores de Copilot distingue un `403` de rate limit (`X-RateLimit-Remaining: 0` o `Retry-After`) de un rechazo real. La espera usa `Retry-After`, después `X-RateLimit-Reset` futuro y, si faltan, un plazo de seguridad; conserva las cifras previas sin pedir otra autenticación.

## Referencias técnicas anteriores

Las revisiones anteriores tomaron como referencia `4ce788775e0cb3ec779d353b2ac9f9d7e8765bb4` (23 septiembre 2026) y `v0.8.0-beta.5` (`f7e38d7608da061e609e6d0c8285531e56c2f950`, 8 noviembre 2026). La proyección `UsagePace` se retiró el 26 de octubre; las alertas actuales responden a umbrales observados, límite alcanzado y reposición (sin re-dispararse en ventanas rolling cuyo `resetsAt` avanza antes de que venza el anterior).

## Revisión manual de un proveedor

1. Consultar sus notas y fuentes oficiales y, cuando resulte útil, los cambios de la implementación de referencia. Registrar la versión y el contrato concreto que afecta a Altillo.
2. Adaptar el cambio en el collector correspondiente sin importar datos ni depender de la ejecución de otra app de uso. Conservar las atribuciones cuando se adapte código.
3. Añadir fixtures que reproduzcan el contrato y sus fallos, y ejecutar los tests de AltilloUsage. Las pruebas sintéticas no sustituyen un login o una renovación real.
4. Actualizar esta guía y ThirdPartyNotices si cambia la procedencia o el flujo de datos. La validación real y la publicación se registran por separado.
