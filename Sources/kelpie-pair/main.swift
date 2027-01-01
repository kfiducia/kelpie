// kelpie-pair: pairs a phone with this Mac through a QR code and a single-use bootstrap key.
// The logic is in KelpiePairCore: PairCommand.swift for the command line, Session.swift for the
// order of the screens, Pairing.swift for the order of events on the socket, Accept.swift for the
// forced command the bootstrap key runs. JSON.md (next to this file) is the `--json` contract.
import Darwin
import KelpiePairCore

exit(PairCommand.main(Array(CommandLine.arguments.dropFirst())))
