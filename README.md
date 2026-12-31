# LimpiaFotos para iPhone (App nativa iOS — SwiftUI + PhotoKit + Apple Vision)

Aplicación **100% nativa de iOS** que analiza y limpia directamente tu fototeca del iPhone **sin subir nada a internet**:

* **Duplicados exactos (fotos y videos):** Agrupa por tamaño real y calcula `CryptoKit.SHA256` en streaming para identificar copias idénticas sin saturar la memoria RAM.
* **Fotos similares y ráfagas:** Usa **Apple Vision (`VNGenerateImageFeaturePrintRequest`)** en tu propio iPhone y elige automáticamente la **★ Mejor toma** según nitidez, resolución y exposición.
* **Videos más pesados:** Lista todos tus videos de mayor a menor tamaño (4K, 1080p, duración) con reproductor nativo `AVPlayer`.
* **Borrosas, oscuras y capturas de pantalla:** Detección nativa de capturas (`PHAssetMediaSubtype.photoScreenshot`), varianza Laplaciana para desenfoque y análisis de luminosidad.
* **Modo Swipe rápido:** Desliza tarjetas a la izquierda (papelera) o derecha (conservar) con vibración háptica y botón **Deshacer**.
* **Eliminación segura con PhotoKit:** Todo pasa primero por la pestaña **Papelera** y, al confirmar, iOS solicita tu autorización oficial y mueve los elementos a **Fotos → Utilidades → Eliminados** (recuperables por 30 días o vaciables al instante).

---

## Cómo instalarla en tu iPhone con SideStore (gratis, sin Mac ni Xcode)

### Paso 1: Compilar `LimpiaFotos.ipa` gratis en la nube (GitHub Actions)
1. Sube esta carpeta (`LimpiaFotos-iOS`) a un repositorio de [GitHub](https://github.com).
2. En **Actions → Compilar LimpiaFotos iOS (.ipa + SideStore Source)** el servidor macOS de GitHub compila la app en ~2–3 minutos y publica en **Releases**:
   * `LimpiaFotos.ipa` (instalación directa)
   * `source.json` (fuente compatible con SideStore para instalar/actualizar en 1 toque)

### Paso 2: Instalar SideStore en tu iPhone (solo se usa PC una vez)
Sigue la guía oficial en [docs.sidestore.io](https://docs.sidestore.io/docs/installation/prerequisites):
1. En tu iPhone instala **WireGuard** (o **LocalDevVPN / StosVPN**) desde la App Store y activa el túnel de SideStore.
2. En tu PC (Windows/Linux/Mac), instala **iloader**, conecta tu iPhone por cable USB, inicia sesión con tu Apple Account y elige **Install SideStore (Stable)**.
3. En el iPhone confía en tu certificado (**Configuración → General → VPN y administración de dispositivos**), activa **Modo de desarrollador** (**Configuración → Privacidad y seguridad**), abre SideStore con la VPN activa y pulsa **7 DAYS** junto a SideStore para completar la configuración inicial. *(A partir de aquí ya no vuelves a necesitar computadora).*

### Paso 3: Instalar LimpiaFotos en SideStore
Asegúrate de tener **Wi-Fi + VPN de SideStore** activados y elige cualquiera de estas dos formas:
* **Opción A (Manual con `.ipa`):** Descarga `LimpiaFotos.ipa` desde **Releases** en Safari (se guarda en **Archivos → Descargas**), abre **SideStore → My Apps → `+`** y selecciona `LimpiaFotos.ipa`.
* **Opción B (Como Fuente de SideStore — si tu repo es público):** En **SideStore → Sources → `+`** pega:
  `https://github.com/<TU_USUARIO>/<TU_REPO>/releases/download/latest/source.json`
  y pulsa **Install** en **LimpiaFotos**.

> **Renovación cada 7 días sin PC:** Con cuenta gratuita de Apple, solo recuerda pulsar **Refresh All** en SideStore (con Wi-Fi y la VPN activada) una vez por semana — incluso puedes automatizarlo con la app **Atajos** del iPhone.
