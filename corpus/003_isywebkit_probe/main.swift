// Native reference for the ISyWebKit probe.
//
// Compiled on Linux with the *same* source file that ships inside the iOS app
// (ISyWebKit/Core/ip2pwa_probe.swift), so the reference is a build of the
// shipped code rather than a re-implementation of it.
// No Foundation: CommandLine and Int64 are stdlib, which keeps the build fast.
let args = CommandLine.arguments
let a = args.count > 1 ? (Int64(args[1]) ?? 7) : 7
let b = args.count > 2 ? (Int64(args[2]) ?? 11) : 11
let c = args.count > 3 ? (Int64(args[3]) ?? 13) : 13

print(ip2pwa_probe(a, b, c))
