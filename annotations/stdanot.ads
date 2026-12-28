-- stdanot.ads — standard annotations (compiler registry; never compiled)
import "lsp.server"

annotation deprecated(message : string?)               : warn
annotation experimental(message : string?)             : warn
annotation forbidden(reason : string?)                 : err
annotation note(text : string)                         : info
-- reserved for their consumers' arrival: doc (LSP hover), mustUse, nostrip
