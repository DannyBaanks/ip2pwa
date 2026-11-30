// Native reference for the second probe, compiled from the same shipped source.
let args = CommandLine.arguments
let a = args.count > 1 ? (Int64(args[1]) ?? 7) : 7
let b = args.count > 2 ? (Int64(args[2]) ?? 11) : 11
print(ip2pwa_fold(a, b))
