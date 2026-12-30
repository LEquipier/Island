import CoreGraphics
import Foundation
import IslandCore

extension IslandEvent {
    var providerPet: ProviderPet { ProviderPet.resolve(agent: agent, model: model) }
}

/// Finite keys keep the frame cache independent of user-supplied model IDs.
enum ProviderPet: String, CaseIterable {
    case openAI = "OpenAI", claude = "Claude", gemini = "Gemini", deepSeek = "DeepSeek"
    case kimi = "Kimi", qwen = "Qwen", grok = "Grok", glm = "GLM"
    case miniMax = "MiniMax", mistral = "Mistral", mimo = "MiMo", doubao = "Doubao"
    case llama = "Llama", cohere = "Cohere", cursor = "Cursor", antigravity = "Antigravity"
    case openCode = "OpenCode", copilot = "Copilot", vscode = "VS Code", trae = "Trae"
    case devin = "Devin", droid = "Droid", qoder = "Qoder", codeBuddy = "CodeBuddy"
    case workBuddy = "WorkBuddy", kiro = "Kiro", hermes = "Hermes", amp = "Amp"
    case pi = "Pi", ohMyPi = "Oh My Pi", gajae = "Gajae", openClaw = "OpenClaw"
    case island = "Island"

    private static let families: [String: Self] = [
        "openai": .openAI, "codex": .openAI, "gpt": .openAI, "chatgpt": .openAI,
        "o1": .openAI, "o3": .openAI, "o4": .openAI,
        "anthropic": .claude, "claude": .claude, "opus": .claude, "sonnet": .claude, "haiku": .claude,
        "gemini": .gemini, "gemma": .gemini, "deepseek": .deepSeek, "deepseekr1": .deepSeek,
        "kimi": .kimi, "moonshot": .kimi, "moonshotai": .kimi, "qwen": .qwen, "qwq": .qwen,
        "grok": .grok, "xai": .grok, "glm": .glm, "zai": .glm, "zhipu": .glm, "zhipuai": .glm,
        "minimax": .miniMax, "mistral": .mistral, "codestral": .mistral, "devstral": .mistral,
        "mixtral": .mistral, "mimo": .mimo, "doubao": .doubao, "seed": .doubao,
        "llama": .llama, "cohere": .cohere, "composer": .cursor
    ]

    static func resolve(agent: String, model: String) -> Self {
        // Resolve the model component before the serving namespace (e.g. openai/claude-…).
        let name = model.prefix(192).lowercased()
        for part in name.split(whereSeparator: { "/:".contains($0) }).reversed() {
            for token in part.split(whereSeparator: { ".-_ ".contains($0) }) {
                if let family = families[String(token)] { return family }
                if let digit = token.firstIndex(where: \.isNumber), digit != token.startIndex,
                   let family = families[String(token[..<digit])] { return family }
            }
        }
        let id = agent.lowercased()
        if let family = families[id] { return family }
        switch id {
        case "claude-desktop", "claude-code": return .claude
        case "agy", "antigravity": return .antigravity
        case "dsh", "codewhale", "deepseek-harness": return .deepSeek
        case "kimi-code", "kimicode": return .kimi
        case "qwenwork", "qwencode": return .qwen
        case "zcode", "z.ai": return .glm
        case "doubaowork": return .doubao
        case "mistralvibe", "vibe": return .mistral
        case "mimocode": return .mimo
        case "minimaxcn": return .miniMax
        case "cursor": return .cursor
        case "opencode": return .openCode
        case "copilot": return .copilot
        case "vscodeagent": return .vscode
        case "trae", "traecn": return .trae
        case "devin": return .devin
        case "droid": return .droid
        case "qoder", "qodercn", "qoderwork": return .qoder
        case "codebuddy": return .codeBuddy
        case "workbuddy": return .workBuddy
        case "kiro": return .kiro
        case "hermes": return .hermes
        case "amp": return .amp
        case "pi": return .pi
        case "ohmypi": return .ohMyPi
        case "gajae", "gajaecode": return .gajae
        case "openclaw": return .openClaw
        default: return .island
        }
    }

    var period: Double {
        switch self {
        case .amp, .miniMax, .workBuddy, .antigravity: return 1
        case .qwen, .grok, .mistral, .cursor, .pi, .hermes, .trae, .mimo: return 1.5
        case .kimi, .deepSeek, .gemini, .llama, .kiro: return 2.5
        default: return 2
        }
    }
}

// A nine-pixel stage. Each character has a separate silhouette and pose sequence.
// '#' body, '+' shadow, '*' highlight, 'o' accent, '_' cutout. Dots are transparent.
private struct PixelStage {
    var tint: UInt32 = 0x72EACC
    var accent: UInt32 = 0xFFCC67
    var cells = [UInt8](repeating: 0, count: 81)

    mutating func stamp(_ x: Int, _ y: Int, _ lines: String...) {
        for (row, line) in lines.enumerated() {
            for (col, pixel) in line.utf8.enumerated() where pixel != 46 {
                let i = x + col, j = y + row
                assert((0...8).contains(i) && (0...8).contains(j))
                if (0...8).contains(i) && (0...8).contains(j) {
                    cells[j * 9 + i] = pixel == 95 ? 0 : pixel
                }
            }
        }
    }

    init(_ pet: ProviderPet, _ f: Int) {
        let up = [0, 0, 1, 1, 1, 0, 0, 0][f]
        let step = [0, 1, 2, 2, 1, 0, 0, 0][f]
        let blink = f == 6
        switch pet {
        case .openAI: // Mint weave. Dark crossings stay fixed under the travelling light.
            tint = 0x7DE7CF
            accent = 0x339B88
            stamp(0, 0, "...###...",
                        ".##..o##.",
                        ".#.##o.#.",
                        "#o.#..#.#",
                        "#.#...#.#",
                        "#.#..#.o#",
                        ".#.o##.#.",
                        ".##o..##.",
                        "...###...")
            // Two neighbouring pixels walk around the outer braid.
            let light = [(3,0), (6,1), (8,3), (7,6), (4,8), (1,7), (0,4), (1,1)][f]
            if f == 2 || f == 3 || f == 6 { stamp(light.0, light.1, "*", "*") }
            else { stamp(light.0, light.1, "**") }
        case .claude: // A crab waves alternating claws.
            tint = 0xFF9469
            stamp(1, 3, ".#...#.", "#######", "##_##_#", ".+++++.")
            stamp(1, 7, up == 1 ? "#.#..##" : "##..#.#")
            stamp(0, 1 + up, "#.#", "##", "+")
            stamp(6, 2 - up, "#.#", ".##", "..+")
            if blink { stamp(3, 5, "####") }
        case .gemini: // Two stars trade light.
            tint = 0x86AAFF; accent = 0xED9BFF
            stamp(0, 2, "...#...", "..###..", "##***##", "..###..", "...#...")
            if up == 0 { stamp(3, 1, "#"); stamp(3, 7, "+") }
            stamp(6, 0, ".o.", up == 1 ? "o*o" : ".*.", ".o.")
            if f == 0 || f == 4 { stamp(0, 7, "o"); stamp(7, 6, "*") }
        case .deepSeek: // Whale spout and tail.
            tint = 0x589EFF; accent = 0x72E8FF
            stamp(2, 3, "..####.", ".######", "####_##", "++####+", ".****+.")
            stamp(0, 2 + up, "#.#", "###", ".+")
            if f < 6 { stamp(5, 2 - step, "o"); stamp(4, 1 - up, "o.o") }
        case .kimi: // Crescent and an orbiting point.
            tint = 0xB8C4FF
            stamp(0, 0, "...###", "..##", ".##", ".#+", ".#+", ".##...#", "..####", "...+++")
            let orbit = [(6,1),(7,2),(7,3),(6,4),(5,4),(4,3),(4,2),(5,1)][f]
            stamp(orbit.0, orbit.1, "o*")
        case .qwen: // Folding butterfly wings.
            tint = 0xAB88FF; accent = 0xF1A9FF
            stamp(3, 0, "o.o", ".*.", ".#.", ".#.", ".#.", ".+.", ".+.")
            stamp(step, 2, "##", "#o", ".#", "++", "#.")
            stamp(7-step, 2, "##", "o#", "#.", "++", ".#")
        case .grok: // Sweeping comet.
            tint = 0xD6EEFF; accent = 0xB599FF
            stamp(3+up, 1-up, ".##.", "#**#", "#*##", ".++.")
            stamp(1+up, 4-up, "..#.", ".#+", "o+")
            stamp(f % 3, 7, "+")
            if f % 4 < 2 { stamp(0,5,"o"); stamp(3,8,"*") }
        case .glm: // A jade prism with a travelling seam.
            tint = 0x50DEBC; accent = 0x61A7FF
            stamp(0, 0, "....*....", "..**#**..", ".*#####*.", ".###+ooo.", ".###+ooo.", ".###+ooo.", "..##+oo..", "....+....")
            stamp(3+step, 3, "*","*","*")
        case .miniMax: // Equalizer.
            tint = 0xFC7597; accent = 0xFFBA60
            for i in 0..<5 {
                let h = [1,2,3,2,1,0,1,2][(f + i * 3) % 8]
                for j in (4-h)...(4+h) { stamp(i*2, j, i % 2 == 0 ? "#" : "o") }
            }
        case .mistral: // Three ribbons of wind.
            tint = 0xFFB24C; accent = 0xFF6C55
            stamp(step,1,"#####","....#")
            stamp(2-step,3,"*******")
            stamp(up,5,".oooooo","oo...oo",".....+")
        case .mimo: // Rabbit ears tilt before a hop.
            tint = 0xF6D7AE; accent = 0xFF9292
            stamp(2-up,0,"##","#o","##")
            stamp(5+up,0,"##","o#","##")
            stamp(1,3-up,".#####.","#######","#_###_#","###o###",".+++++.")
        case .doubao: // Steaming dumpling.
            tint = 0xFFEBCC; accent = 0xFF9279
            stamp(0,3,"...##....","..####...",".######..","##_###_##","###ooo###",".+++++++.")
            stamp(3+up,0,"*.*",".+")
            if blink { stamp(2,6,"#####") }
        case .llama:
            tint = 0xB7DEFF; accent = 0xFFA6B3
            stamp(2,up,"#...#","#...#","#####","#_#_#","#ooo#",".###.",".#+.",".#+.")
        case .cohere:
            tint = 0x75D9A4; accent = 0xFD9366
            stamp(step,1,".##.","####","####",".++.")
            stamp(5-step,4,".oo.","oooo","oooo",".oo.")
        case .cursor:
            tint = 0xE6EBFF; accent = 0x96B1FE
            stamp(1+up,1+up,"#","##","#*#","#**#","#**##","#_#","...+")
            if up == 0 { stamp(3,0,"o"); stamp(0,3,"o") }
        case .antigravity: // Rocket with alternating exhaust.
            tint = 0xBD94FF; accent = 0xFF8368
            stamp(1,1-up,"...*...","..###..","..#_#..",".#####.","##+++##","#..o..#")
            stamp(3,7-up, f % 2 == 0 ? "o*o" : ".o.",".o.")
        case .openCode:
            tint = 0xBFCFE8
            stamp(0,1,"#########","#_______#","#_*_____#","#__*____#","#_*_____#","#_______#","+++++++++")
            if f < 5 { stamp(4,5,"ooo") }
        case .copilot:
            tint = 0x9A8EFF; accent = 0x58ECF7
            stamp(0,1,"..#####..",".#.....#.","###...###","#oo###oo#","#oo#.#oo#",".++...++.")
            stamp(1+up,4,"*....*")
            if blink { stamp(1,5,"++...++") }
        case .vscode:
            tint = 0x51B1FF
            stamp(0,1,"......##","#....###",".#..##+#","..###.+#",".#..##+#","#....###","......##")
            stamp(4+step,3-up,"*")
        case .trae:
            tint = 0x60E393; accent = 0xC6FF88
            stamp(1,1,".#####.","##___##","##_*_##",".+++++#",".....##","..####.")
            stamp(step,7,"oo+")
        case .devin:
            tint = 0x6CCFFF
            stamp(0,1,"...###...",".#######.","##+++++##","#_______#","##+++++##",".#######.","...+++...")
            stamp(1+2*step,4,"**")
        case .droid:
            tint = 0xFEB475; accent = 0xF47250
            stamp(1,1,"#######","#+++++#","#_____#","#o___o#","#######",".+.+.+.")
            stamp(0,3+up,"o.......o")
            stamp(1,7,"++...++")
        case .qoder:
            tint = 0xFF9957
            stamp(1,1,"#.....#","##...##","#######","#_###_#","**###**",".**_**.","..+++..")
            stamp(0,6-up,"#.......#")
            if blink { stamp(2,4,"#####") }
        case .codeBuddy:
            tint = 0xFFD279; accent = 0xFF8B89
            stamp(1,2,".#####.","#######","#_###_#","###_###",".##o##.")
            stamp(0,2+up,"+.......+","+.......+")
            stamp(4,7,"o")
        case .workBuddy:
            tint = 0xFFCC53; accent = 0xA3DCFF
            stamp(1,3,".#####.","+#_#_#+","##+++##",".#####.","...+...")
            stamp(0,1-up,".oo...oo.","oooo.oooo")
        case .kiro:
            tint = 0xC39BFF
            stamp(1,1-up,"..###..",".#####.","#######","##_#_##","##_#_##","#######",up == 1 ? "##.##.#" : "#.##.##")
        case .hermes:
            tint = 0xFF934A
            stamp(0,1+up,"******..#",".#####.##","..######.","...####..","..+++....")
            stamp(step,7,"+++")
        case .amp:
            tint = 0xFFE158
            stamp(1+up,0,"...##","..##.",".##..","#######","..###","..##.",".##..",".#...")
            if f % 4 < 2 { stamp(0,2,"*"); stamp(8,6,"*") }
        case .pi:
            tint = 0xF185CD
            stamp(1,1,"..###..",".#####.","#######","#_###_#",".+++++.")
            stamp(1,6,up == 1 ? ".#.#.#." : "#.#.#..","..#.#.#")
        case .ohMyPi:
            tint = 0xFF9083
            stamp(1,1,".#####.","#######","#_###_#","#######",".+++++.")
            stamp(0,6,up == 1 ? "##.#.#.##" : ".#######.","+..+.+..+")
        case .gajae:
            tint = 0xFF774F
            stamp(1,1,".o...o.","..###..","..#_#..",".#####.","..+++..","..###..","..+++..")
            stamp(0,1+up,"##.....##","##.....##")
        case .openClaw:
            tint = 0xFF595C
            stamp(0,1,"##.....##","###...###",".##...##.","..#####..","...###...","...+++...")
            stamp(2,up,"#...#")
            stamp(4,7,"#")
        case .island:
            stamp(1,2,".#..#.","#.##.#","######",up == 1 ? ".####." : "##..##")
        }
    }

    func image() -> CGImage? {
        guard let ctx = CGContext(data: nil, width: 80, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        func color(_ value: UInt32, shade: CGFloat = 1) -> CGColor {
            CGColor(red: CGFloat(value >> 16) / 255 * shade, green: CGFloat(value >> 8 & 255) / 255 * shade,
                    blue: CGFloat(value & 255) / 255 * shade, alpha: 1)
        }
        let palette = [35:color(tint), 43:color(tint, shade: 0.64), 42:color(0xFFFFFF), 111:color(accent)]
        // Whole device pixels at 1x and 2x. The 18pt canvas fits left of the activity badge.
        for (index, pixel) in cells.enumerated() {
            guard let ink = palette[Int(pixel)] else { continue }
            ctx.setFillColor(ink)
            ctx.fill(CGRect(x: 4 + (index % 9) * 8, y: 4 + (8 - index / 9) * 8, width: 8, height: 8))
        }
        return ctx.makeImage()
    }
}

@MainActor enum ProviderArtwork {
    private static var cache = [ProviderPet: [CGImage]]()

    static func frames(_ pet: ProviderPet) -> [CGImage] {
        if let cached = cache[pet] { return cached }
        var images = [[UInt8]: CGImage]()
        let result = (0..<8).compactMap { i -> CGImage? in
            let pose = PixelStage(pet, i)
            if let existing = images[pose.cells] { return existing }
            let image = pose.image()
            images[pose.cells] = image
            return image
        }
        cache[pet] = result
        return result
    }
}
