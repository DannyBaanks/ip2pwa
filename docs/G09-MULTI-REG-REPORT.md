# G09 — ABI-MULTI-01/02: retorno de dos registros ARM64 → WASM

Fecha 2026-11-30. Base `ip2pwa@ab025c8`, rama `exp/abi-recovery`.
Código: `src/wasm.zig` (sha256 `132c8b6bbe87a6a6…`), `src/contracts.zig`
(`502477aa6cbedb19…`), `src/a64.zig` (`d035be467cd0c0d6…`),
`tools/two_reg_gate.sh`.

Comando reproducible:

```
./tools/two_reg_gate.sh
```

## Hipótesis

> El modelo de ejecución de ip2pwa (registros en memoria lineal, funciones
> `()->()`) ya preserva un retorno de dos registros entre funciones del guest, y
> sólo falta que un **externo declarado** pueda escribir más de un registro.

Falsación: si `ip2pwa_pair_use(x)` (que consume x0 y x1) no coincide con la
referencia nativa, o si `ip2pwa_pair_pass(x)` no devuelve ambos registros, la
hipótesis cae.

## Contrato (fuente primaria)

AAPCS64 devuelve un agregado de 16 bytes en `x0:x1`; en x86_64 el mismo agregado
vuelve en `RAX:RDX`. El fixture usa `struct { long a; long b; }` y el contrato
declarado en `contracts.zig`:

```zig
.symbol = "ip2pwa_pair",
.params = &.{"i64"},
.rets   = &.{ "i64", "i64" },   // x0 = arg ; x1 = 2*arg + 1
```

Una sola declaración alimenta las dos implementaciones: el stub wasm y el
intérprete ARM64. Ninguna de las dos deriva la semántica del nombre manglado.

## Defectos encontrados y corregidos

1. **Orden de cuerpos en la sección `code`**: los externos se emitían antes que
   las funciones del guest, mientras los índices de llamada (`2+callee`,
   `2+n+ext`) suponían lo contrario. Latente mientras un programa no mezclara
   ambos; corregido emitiendo guest → externos → regbase.
2. **Grupo de locales del stub**: se emitía `count, tipo` sin el contador `n`
   del grupo, de modo que `0x41` se leía como tipo de valor y el módulo no
   validaba. Corregido.
3. **Tipo del export `regbase`**: se reutilizó `(i64)->i32` (el de `resolve`),
   así que llamarlo sin argumentos lanzaba *"Cannot convert undefined to a
   BigInt"*. Corregido con un tipo `()->i32` propio.
4. **Export de `regbase`**: longitud de nombre 6 en vez de 7 (`regbase`), que
   corrompía la sección de exports.

Estos cuatro defectos los encontró la validación wasm, no una inspección visual.

## Mecanismo

- Los valores viajan por el **regfile en memoria**, que es el mecanismo propio de
  la arquitectura modelada; no se usa multi-value de wasm ni se fuerzan firmas
  de dos resultados.
- Se exporta `regbase() -> i32` para que el host pueda leer `x0..x3` tras la
  llamada. Sin ese export, "hay dos valores" sería una afirmación no comprobable.
- Ningún valor guest se convierte en puntero del host: `regbase` devuelve una
  dirección *dentro de la memoria lineal* del módulo.

## Resultados (24 casos, O0 y O2)

`native` = referencia nativa x86_64 del mismo `f.c`; `interp` = intérprete ARM64
de ip2pwa; `wasm` = módulo traducido en node.

| caso | entrada | native | interp | wasm x0 | wasm x1 |
|---|---|---|---|---|---|
| `ip2pwa_pair_use` | 7 | 36 | 36 | 36 | 15 |
| `ip2pwa_pair_local` | 7 | 57 | 57 | 57 | 33 |
| `ip2pwa_pair_pass` | 7 | 7,15 | 7,15 | 7 | 15 |
| `ip2pwa_local_pass` | 7 | 8,33 | 8,33 | 8 | 33 |
| `ip2pwa_pair_pass` | −3 | −3,−5 | −3,−5 | −3 | −5 |
| `ip2pwa_local_pass` | −3 | −2,−17 | −2,−17 | −2 | −17 |
| `ip2pwa_pair_use` | 1000003 | 5000016 | 5000016 | 5000016 | 2000007 |
| `ip2pwa_pair_pass` | 1000003 | 1000003,2000007 | idem | 1000003 | 2000007 |

Las 24 filas (4 entradas × 4 funciones × 2 niveles) dan `ok`; ver la salida
completa del gate. Incluye valores negativos (bits superiores no nulos) y
grandes.

## Evidencia wasm

| símbolo | insns | bloques | wasm | sha256 (32) |
|---|---|---|---|---|
| `ip2pwa_pair_pass` | 5 | 2 | 50154 B | `c6b2cd38ca24d0c4b917fb108365517a` |
| `ip2pwa_pair_use` | 7 | 2 | 50233 B | `0db8a2a8f2563a7c008ce63948ce8130` |

Traza de registros (`IP2PWA_REGS=1 node tools/run_wasm.mjs …`):

```
ip2pwa_pair_pass(7)  -> run=7   regs x0=7 x1=15 x2=0 x3=0
ip2pwa_pair_use(7)   -> run=36  regs x0=36 x1=15 x2=0 x3=0
```

## Control negativo

`ip2pwa_undeclared_use` llama a un externo **sin contrato**. El traducido
compila y **falla al ejecutar** (trap), no devuelve un valor fabricado. Es la
prueba de que la capacidad viene de la declaración y no del azar:

```
ok: falla como debe (sin contrato no hay valores)
```

## Limitaciones

- Sólo se soportan contratos con **dos** registros escritos a mano en
  `contracts.zig`. No hay soporte general de N registros.
- El intérprete modela el contrato de fixture; no es un runtime Swift. Para
  `swift_getSingletonMetadata` (META-02) hace falta la metadata real, no un
  contrato de fixture.
- El artefacto real (`ISyWebKit`) **no** declara ningún contrato multi-registro:
  esta fase demuestra el mecanismo y lo deja listo, pero sobre el artefacto
  sigue sin haber metadata que devolver.
- No se usa wasm multi-value; si en el futuro se necesita, es una decisión
  aparte y debe justificarse por la firma ABI, no por conveniencia.

## Veredicto

Gate G09: **DEMONSTRATED** en fixtures ARM64 propios (no Swift), con oráculo
nativo x86_64, intérprete ARM64 y wasm coincidiendo en **ambos** registros, y
control negativo que falla como debe. La parte "contrato de metadata real"
corresponde a G08 y sigue **NOT_DEMONSTRATED**.
