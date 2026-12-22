# AI Usage Menubar

Aplicación nativa de macOS (Swift/SwiftUI) para consultar cuotas de Codex y GitHub Copilot desde la barra de menús, ampliable a otros proveedores.

## Qué muestra

- Codex: porcentaje restante y tiempo exacto aproximado hasta el reset de la ventana de 5h en la barra; ventana semanal, resets y créditos en el panel. El canje exige confirmación explícita y conserva la clave de idempotencia ante resultados inciertos.
- Copilot: porcentaje restante mensual por cada cuenta GitHub CLI autenticada.
- Ambos porcentajes aparecen en la barra con sus logos; al hacer clic se ven resets y detalles. La cuota se actualiza periódicamente.

## Instalar en este Mac

Requiere macOS 13+ y Swift 6. Desde la raíz del repositorio:

```bash
./scripts/install-app.sh
```

Esto construye una versión Release, crea `dist/AI Usage Menubar.app`, la copia a `~/Applications/AI Usage Menubar.app` y la abre. No requiere contraseña de administrador. También puedes ejecutar `./scripts/build-app.sh` y arrastrar el `.app` de `dist` a `/Applications` manualmente.

La app queda instalada en `~/Applications`. En su panel, activa o desactiva **Open at login** para controlar si se inicia automáticamente al entrar en macOS. Si macOS solicita aprobación, ve a **System Settings → General → Login Items**. Activa esta opción después de instalar la app en su ubicación definitiva.

El bundle local está firmado ad-hoc para uso en este Mac, no notarizado para distribución pública. Para distribuirlo a otros Macs hace falta firmar con Developer ID y notarizarlo.

## Vincular GitHub sin API key

La app detecta las cuentas con `gh auth status` y obtiene cada token en tiempo de ejecución mediante `gh auth token`. Los tokens siguen guardados/gestionados por GitHub CLI y no se copian al Keychain de esta app. Se consultan todas las cuentas `github.com` válidas, no solo la activa.

Si no hay sesión, pulsa **Sign in with GitHub CLI**. Se abrirá Terminal con `gh auth login --hostname github.com --git-protocol https --web`; completa el login allí y luego pulsa **Refresh all**. No se necesita API key ni Client ID. Ocultar GitHub en esta app no cierra la sesión CLI.

**Limitación de Copilot:** las cuotas se leen de `GET https://api.github.com/copilot_internal/user`, un endpoint interno/no documentado de GitHub. Informa porcentajes restantes y fechas de reset, pero no es un contrato público estable y puede cambiar o dejar de funcionar.

## Helmcode (experimental)

Flujo soportado: pulsa **Sign in to Helmcode**; se abre una ventana WebKit (almacén web por defecto de la app) con `https://cloud.helmcode.com/login`. `HELMCODE_API_KEY` **no** se usa (sirve para `/v1/models`, no para la cuota).

- **Inicio de sesión:** según el JS público del dashboard, el acceso es por enlace mágico: la página envía `POST /api/auth/magic-link` con tu email y el enlace del correo abre `/verify?token=…` (que hace `POST /api/auth/verify`). Ese enlace suele abrirse en el navegador externo, así que la ventana tiene el botón **Paste sign-in link**: copia la dirección del enlace del correo y pulsa el botón; solo se acepta exactamente `https://cloud.helmcode.com/verify?token=…` (sin otros parámetros, fragmento, credenciales ni puerto). El enlace se lee del portapapeles al pulsar, se carga y **no se guarda ni se registra**; la ventana y su título muestran solo el origen, nunca la URL completa.
- **Orígenes:** la ventana solo navega (nivel superior, incluidas redirecciones) a `https://cloud.helmcode.com`; cualquier otro origen se bloquea con un mensaje. Eso incluye SSO por proveedores externos (Google/Microsoft/Okta/OIDC): su origen depende de la configuración del cliente y no se adivina, por lo que no se admite en la ventana. Los pop-ups abren una ventana hija con la misma política y nunca reemplazan la ventana original.
- **Finalización:** mientras hay un intento de login activo se observa `WKHTTPCookieStore` (con debounce de 1 s) y la carga de páginas de `cloud.helmcode.com` distintas de `/login`/`/verify`. Solo se consulta la cuota si hay cookies aplicables **distintas** de las ya probadas (máx. 20 consultas por intento). El observador se retira al terminar, cerrar la ventana o cerrar sesión.
- **Cookies:** solo se envían a `https://cloud-api.helmcode.com/api/usage/quota` las cookies que un navegador enviaría (RFC 6265): una cookie *host-only* de `helmcode.com` **no** se envía a `cloud-api`; una de dominio `.helmcode.com` sí. Se usa un `URLSession` efímero y aislado (sin almacén de cookies ni caché, sin redirecciones). Solo se guarda el booleano `helmcode.wasConnected` en `UserDefaults`.
- **Sesión:** 401/403 borran los datos mostrados y muestran **Reconnect Helmcode**; otros fallos conservan ese estado. **Sign out** (también disponible en reconexión) detiene el WebView, cierra el observador y borra únicamente cookies/datos web de helmcode.com; mientras se cierra sesión no se inicia ningún trabajo nuevo y los resultados en vuelo se descartan.
- **Consulta:** al arrancar, con **Refresh**/**Refresh all** y cada 15 min (temporizador propio, independiente de Codex/GitHub) mientras haya sesión conectada.
- **Datos:** % restante y tokens ponderados (`weighted_tokens`) brutos. Los modelos de plan no habilitados se omiten; los de pack usan los valores del pack y su caducidad (no es un reset). El reset mensual se **estima** como el primer día del mes siguiente (UTC); no se interpretan campos de reset/fin de periodo ni `unlimited` del servidor (sin evidencia), y nada se muestra como ilimitado.

**Limitaciones:** `GET /api/usage/quota` es privado y sin documentar y puede cambiar; formas desconocidas se rechazan con error. El formato del enlace del correo (`/verify?token=`) se infiere del JS del dashboard y **no se ha verificado** con un correo real. La interfaz de login/reconexión/logout y el flujo real contra Helmcode **no se han verificado manualmente**; las comprobaciones automáticas (`swift run UsageCoreChecks`) cubren parser, ámbito de cookies, política de navegación y ciclo de vida (carreras de refresco/cierre de sesión) con fakes y `URLProtocol` simulado, no WebKit.

## Desarrollo y comprobaciones

```bash
swift build --product AIUsageMenubar
swift run UsageCoreChecks
swift run AIUsageMenubar
```

Las comprobaciones normales no llaman a GitHub ni canjean créditos Codex. Integraciones de solo lectura opcionales:

```bash
swift run UsageCoreChecks --live-codex
swift run UsageCoreChecks --live-copilot-cli
```

Copilot sigue siendo experimental mientras dependa del endpoint interno de GitHub.
