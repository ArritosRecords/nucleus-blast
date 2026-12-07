import Darwin
import NucleusBlastKit

// Nucleus Blast · Logic Pro + Suno MCP. Tout le serveur est dans NucleusBlastKit.
exit(await NucleusBlast.run(arguments: Array(CommandLine.arguments.dropFirst())))
