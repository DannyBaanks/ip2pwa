# META-05 / ORACLE-01 — Validación independiente (y corrección de G08)

Fecha 2026-11-30. Base `ip2pwa@4a9fe36`. Artefacto `ISyWebKit-unsigned.ipa`
sha256 `21d1d8a9…`. Swift local: 6.4 (swift-6.4-RELEASE), Linux x86_64.

## ORACLE-01 — oráculo Swift ejecutable

Sí se consiguió, y **no** depende del artefacto:

```
swiftc -O corpus/009_swift_layout_oracle/main.swift -o /tmp/opencode/swift_oracle
/tmp/opencode/swift_oracle
```

Salida real:

```
Empty                    size=0   stride=1   align=1
OneField                 size=8   stride=8   align=8
TwoFields                size=9   stride=16  align=8
Padded                   size=16  stride=16  align=8
ThreeWords               size=17  stride=24  align=8
TrackMetadataLikeness    size=105 stride=112 align=8
ProviderSnapshotLikeness size=171 stride=176 align=8
```

Alcance: el oráculo fija el **contrato de layout del compilador** (mismo
swiftc 6.4, mismas reglas). No es el binario Darwin: target distinto
(x86_64-linux vs arm64-ios) y las réplicas pueden diferir en algún campo. Se
usa como cota y como contraejemplo, no como igualdad byte a byte.

TOOLCHAIN-01 sigue **parcialmente abierto**: el oráculo Linux funciona; emitir
Mach-O Swift para Darwin sigue bloqueado (`no such module 'SwiftShims'`).

## META-05 — el layout reportado en G08 es FALSO

### 1. `ProviderSnapshot` no es un struct vacío

Fuente del artefacto (`ISyWebKit/Bridge/ProviderBridge.swift:79`):

```swift
public struct ProviderSnapshot: Equatable, Sendable, Codable {
    public var schema: String
    public var provider: String
    public var track: TrackMetadata
    public var playback: PlaybackSnapshot
    public var capabilities: ProviderCapabilities
}
```

Cinco propiedades almacenadas. Un tipo así **no puede** tener `size = 0`. Lo
mismo `TrackMetadata` (`Metadata/TrackMetadata.swift`): siete `Optional`
(`String?`×4, `URL?`×2, `Int?`), oráculo ≈ 105/112/8.

### 2. Incluso un struct vacío tiene `stride = 1`

El oráculo lo dice: `Empty size=0 stride=1 align=1`. El valor reportado en G08
(`stride = 0`) es imposible en Swift.

### 3. Lo que sí sigue en pie

- El accessor ejecutado devuelve **x0 = 0x520b0 y x1 = 0**. Eso es un hecho de
  registros: la ruta lenta del artefacto llamó al runtime y recibió esos dos
  valores.
- La palabra en `x0` tiene kind `0x200` y su `[1]` es el descriptor: la cabecera
  parece la de un metadata de struct.
- Pero el objeto **no** se ha validado: `[-1]` no apunta a una VWT con 8 testigos
  (en `0x52038` hay una tabla de tripletas `(puntero, 15, 2)`, no una VWT), y
  `size/stride` leídos como u64 en `+0x40/+0x48` no son 105/112.

### 4. Búsqueda de la VWT auténtica

Barrido de toda la imagen buscando un par consecutivo `(105,112)` o `(171,176)`:
**ninguno**. Es decir, el artefacto no contiene una VWT con el layout del
oráculo en un par de palabras adyacente, así que:

- o el layout de la réplica Linux no coincide con el Darwin para estos tipos
  (posible, pero no explica `size = 0`),
- o la VWT de estos tipos no está en esta imagen con ese formato,
- o el símbolo `Mf` **no** apunta al address point.

## Corrección de la evidencia histórica

| afirmación de G08 | estado corregido |
|---|---|
| `ProviderSnapshot` size=0 stride=0 align=1 | **FAILED** (tiene 5 campos; stride 0 es imposible) |
| `[1]` es el descriptor | **INFERRED** (coincide, pero el resto del objeto no valida) |
| `[-1]` es la VWT | **FAILED** para estos tipos (contenido incompatible con una VWT) |
| accessor devuelve x0/x1 correctos | **DEMONSTRATED** en registros, sin validación semántica del objeto |

El error se produjo por asumir que `Mf` es el address point y que `[-1]` es la
VWT, y por no contrastar con el fuente del tipo. El oráculo lo detectó.

## Qué hace falta para cerrarlo

1. Localizar la VWT real de un tipo con campos (no vacío) dentro de la imagen, o
   determinar que no está y que el runtime la construye.
2. Verificar qué es exactamente `Mf` para tipos de un módulo con library
   evolution: si es un patrón, una caché o el address point.
3. Sólo entonces comparar `size/stride/align` con el oráculo.

## Veredicto

- ORACLE-01: **DEMONSTRATED** (oráculo Swift ejecutable e independiente).
- META-05: **DEMONSTRATED como falsificación** — demuestra que el layout
  reportado en G08 era incorrecto. La validación *positiva* del layout de un
  tipo con campos queda **NOT_DEMONSTRATED**.

---

# Resolución del hallazgo (misma fecha, continuación)

El informe anterior concluyó que `[-1]` «no es una VWT». **Eso era falso, y el
error era mío**: volqué la VWT en `0x1000530f8` en lugar de `0x1000520f8`
(una página de diferencia al convertir espacio guest → vm). En la dirección
correcta sí hay una VWT con los 8 testigos apuntando a código.

## Causa raíz real: el bit `Incomplete`

`docs/sources/MetadataValues.h:167` (`TargetValueWitnessFlags`):

```
Incomplete = 0x00400000
```

Leído como u32 en `VWT + 0x50` (leerlo como u64 mezcla `extraInhabitantCount`):

| tipo | fields | flags | incomplete | size | stride |
|---|---:|---|---|---:|---:|
| `ContentView` | 1 | `0x00010007` (alignMask 7, IsNonPOD) | **no** | 16 | 16 |
| `DiagnosticsView` | 3 | `0x00400000` | **SI** | 0 | 0 |
| `TrackMetadata` | 7 | `0x00400000` | **SI** | 0 | 0 |
| `ProviderSnapshot` | 5 | `0x00400000` | **SI** | 0 | 0 |

El número de campos se verificó en el **field descriptor** del artefacto
(`descriptor+16` → `FieldDescriptor.NumFields`), no en el fuente: 7, 5, 3, 1.

## Qué significa

- La metadata **existe** y su cabecera es válida (kind, descriptor, VWT).
- Para los tipos con `Incomplete`, `size`/`stride` son **placeholder**: el
  runtime debe completar el layout. Devolverlos como `State = Complete` era una
  invención mía, no un dato del artefacto.
- `ContentView` sí está completa y su VWT es utilizable.

## Corrección aplicada

`metaPairs` omite las parejas con `Incomplete`; el stub responde `unreachable`.
Resultado: los 4 accessors con metadata incompleta **fallan** y `ContentView`
sigue devolviendo su metadata completa. Gate: `tools/metadata_gate.sh`.

## Veredicto revisado

| dimensión | estado |
|---|---|
| metadata presente con cabecera válida | **DEMONSTRATED** |
| detección de metadata incompleta (bit ABI) | **DEMONSTRATED** |
| devolver `Complete` solo si no está incompleta | **DEMONSTRATED** |
| layout de un tipo con campos validado contra oráculo | **NOT_DEMONSTRATED** (requiere completar la metadata) |
| completar metadata en runtime | **NOT_DEMONSTRATED** — siguiente bloqueo |

El error de interpretación queda registrado; el de la página, también.
