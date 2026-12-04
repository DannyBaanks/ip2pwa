# Aceptación — completar en el repo destino

Proyecto: ip2pwa (intérprete ARM64 + suite por encoding)
Commit de baseline: el clon local tras el autosync
Origen: Linux (POSIX) → Destino: Windows nativo (`win32`, Zig 0.16.0)
Procedencia de plantillas: `CrossPlatform-Parity/templates/PARITY_ACCEPTANCE.md`

## Adaptación: versión de toolchain, no código

El repo declara Zig 0.16 (`README`: "Zig 0.16"; `zig build test` comprueba la
interfaz). El host Windows traía por defecto **Zig 0.17.0**, que rompe en
`build.zig:20` (`no field named 'args' in struct 'Build'`). Se instaló Zig
**0.16.0** en `D:\tools\zig-x86_64-windows-0.16.0` (extracción completa;
20 832 entradas del zip oficial) y la suite se ejecutó con ese binario:

```powershell
$env:PATH = "D:\tools\zig-x86_64-windows-0.16.0;$env:PATH"
cd ip2pwa; zig build test; zig build isa
```

## Resultados

| Caso/contrato | Windows nativo | Evidencia |
| --- | --- | --- |
| `zig build test` con Zig 0.16.0 | **DEMONSTRATED** (exit 0) | log `win-tests/zig16-ip2pwa.log` |
| Código portable | DEMONSTRATED | sin cambios en el repo |
| Zig 0.17.0 | NOT_DEMONSTRATED (declarado) | el repo fija la versión en 0.16 |

Restricciones de seguridad que no pueden degradarse: el binario corre aislado de
los tests; la descarga e instalación de Zig es local al host, sin cambios en el
repo.

Veredicto: **PASS** con la versión de toolchain que el proyecto declara. Nota de
mantenimiento: fijar la versión de Zig en el README/CI evita este falso negativo.