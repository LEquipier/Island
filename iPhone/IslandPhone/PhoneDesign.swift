import SwiftUI
import IslandCore

enum Ink {
    static let background = Color(red:0.034,green:0.038,blue:0.047)
    static let card = Color(red:0.094,green:0.101,blue:0.119)
    static let blue = Color(red:0.34,green:0.69,blue:1)
    static let green = Color(red:0.34,green:0.85,blue:0.58)
    static let orange = Color(red:1,green:0.67,blue:0.36)
    static let red = Color(red:1,green:0.43,blue:0.43)
    static let violet = Color(red:0.73,green:0.61,blue:1)
    static let subtle = Color.white.opacity(0.49)
}

extension IslandPhase {
    var caption: String {
        switch self {
        case .started,.working: return words("运行中","Working")
        case .approval: return words("等待审批","Approval")
        case .question: return words("等待回答","Question")
        case .plan: return words("审阅计划","Plan")
        case .waiting: return words("等待输入","Waiting")
        case .idle: return words("就绪","Ready")
        case .completed: return words("已完成","Done")
        case .failed: return words("失败","Failed")
        case .ended: return words("已结束","Ended")
        }
    }

    var symbol: String {
        switch self {
        case .started,.working: return "waveform"
        case .approval: return "hand.raised.fill"
        case .question: return "questionmark.bubble.fill"
        case .plan: return "list.bullet.clipboard"
        case .waiting: return "ellipsis.bubble.fill"
        case .idle: return "circle"
        case .completed: return "checkmark"
        case .failed: return "exclamationmark.triangle.fill"
        case .ended: return "xmark"
        }
    }

    var tint: Color {
        switch self {
        case .started,.working: return Ink.blue
        case .approval,.waiting: return Ink.orange
        case .question,.plan: return Ink.violet
        case .completed: return Ink.green
        case .failed: return Ink.red
        case .idle,.ended: return Ink.subtle
        }
    }
}

struct PhaseLabel: View {
    let phase: IslandPhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        HStack(spacing:5) {
            if phase.active && !reduceMotion {
                Image(systemName:phase.symbol).symbolEffect(.variableColor.iterative,options:.repeating)
            } else { Image(systemName:phase.symbol) }
            Text(phase.caption)
        }.font(.caption.weight(.semibold)).foregroundStyle(phase.tint)
            .padding(.horizontal,9).padding(.vertical,5)
            .background(phase.tint.opacity(0.12),in:Capsule())
            .accessibilityElement(children:.combine)
    }
}

struct AgentBadge: View {
    let agent: String
    var size: CGFloat = 28
    private var hue: Color {
        switch agent {
        case "claude","claude-desktop": return Color(red:0.96,green:0.58,blue:0.38)
        case "codex": return Color.white.opacity(0.92)
        case "gemini","antigravity": return Ink.blue
        case "pi","ohmypi": return Ink.violet
        default: return Ink.green
        }
    }
    private var icon: String {
        switch agent {
        case "claude","claude-desktop": return "asterisk"
        case "codex": return "command"
        case "gemini","antigravity": return "sparkle"
        case "pi","ohmypi": return "function"
        default: return "terminal.fill"
        }
    }
    var body: some View {
        Image(systemName:icon).font(.system(size:size * 0.54,weight:.semibold)).foregroundStyle(hue)
            .frame(width:size,height:size).background(hue.opacity(0.12),in:RoundedRectangle(cornerRadius:size*0.33))
            .accessibilityHidden(true)
    }
}

/// Matches the simple pixel emblem in the app icon at any scale.
struct PhoneIslandMark: View {
    var width: CGFloat = 104
    var body: some View {
        HStack(spacing:width*0.14) {
            Canvas { context, size in
                let graph = ["010010", "101101", "111111", "110011"]
                let bit = size.width / 6
                for (row, line) in graph.enumerated() {
                    for (col, pixel) in line.enumerated() where pixel == "1" {
                        let box = CGRect(x:CGFloat(col)*bit,y:CGFloat(row)*bit,width:bit * 0.83,height:bit * 0.83)
                        context.fill(Path(roundedRect:box,cornerRadius:bit*0.085), with:.color(.white))
                    }
                }
            }.frame(width:width*0.39,height:width*0.26)
            VStack(spacing:width*0.011) {
                ForEach(0..<4,id:\.self) { i in
                    RoundedRectangle(cornerRadius:width*0.006)
                        .fill(Ink.blue.mixWhite(Double(i)*0.07)).frame(width:width*0.053,height:width*0.053)
                }
            }
        }
        .frame(width:width,height:width*0.53)
        .background(LinearGradient(colors:[.black,Color(white:0.11)],startPoint:.top,endPoint:.bottom),in:RoundedRectangle(cornerRadius:width*0.18))
        .overlay(RoundedRectangle(cornerRadius:width*0.18).strokeBorder(.white.opacity(0.18),lineWidth:0.8))
        .shadow(color:.black.opacity(0.4),radius:5,y:3)
        .accessibilityHidden(true)
    }
}

private extension Color {
    func mixWhite(_ level: Double) -> Color { Color(red:0.34+level,green:0.69+level*0.7,blue:1) }
}

struct PhoneButtonStyle: ButtonStyle {
    var color = Ink.blue
    var primary = true
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.body.weight(.semibold)).frame(maxWidth:.infinity,minHeight:52)
            .foregroundStyle(primary ? Color.black : color)
            .background(primary ? color : color.opacity(0.13),in:RoundedRectangle(cornerRadius:16,style:.continuous))
            .scaleEffect(configuration.isPressed ? 0.982 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.easeOut(duration:0.12),value:configuration.isPressed)
    }
}

struct CardSurface: ViewModifier {
    var radius: CGFloat = 19
    func body(content: Content) -> some View {
        content.background(Ink.card,in:RoundedRectangle(cornerRadius:radius,style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:radius,style:.continuous).strokeBorder(.white.opacity(0.055),lineWidth:1))
    }
}

extension View {
    func phoneCard(radius: CGFloat = 19) -> some View { modifier(CardSurface(radius:radius)) }
}

struct RelativeAge: View {
    let date: Date
    var body: some View {
        TimelineView(.periodic(from:.now,by:15)) { clock in
            let seconds = max(0,Int(clock.date.timeIntervalSince(date)))
            Text(seconds < 60 ? words("刚刚","now") : (seconds < 3600 ? words("\(seconds / 60) 分钟前","\(seconds / 60)m ago") :
                (seconds < 86400 ? words("\(seconds / 3600) 小时前","\(seconds / 3600)h ago") : words("\(seconds / 86400) 天前","\(seconds / 86400)d ago"))))
        }.font(.caption).foregroundStyle(Ink.subtle)
    }
}
