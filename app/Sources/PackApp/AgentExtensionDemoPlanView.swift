import SwiftUI
import PackCore

@MainActor
struct AgentExtensionDemoPlanView: View {
    let plan: AgentExtensionDemoPlan
    @State private var hour = 9
    @State private var minute = 0
    @State private var reference = Date()
    @State private var zone = TimeZone.current

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("计划预演 · 合成资料，未连接、未授权").font(.headline)
            Text("如接入，拟只读以下两份指定资料。不扫描目录、不读取整个工作区、不写回、不上传，不发群。")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(plan.sources) { source in
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: "\(source.connector) · \(source.title)").bold()
                    Text(verbatim: "只读样例字段：\(source.fields.joined(separator: "、"))")
                    Text(verbatim: source.sample).textSelection(.enabled)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if plan.conflictingDates {
                Text("演练发现两个交付日期不一致，提醒草稿保留分歧，不替用户选日期。")
                    .font(.caption)
            }
            DisclosureGroup("查看模拟表单与提醒草稿（不会发送）") {
                Text(verbatim: plan.submissionSample).textSelection(.enabled)
                Divider()
                Text(verbatim: plan.deliverySample).textSelection(.enabled)
            }
            Divider()
            Text("试排提醒时间 · 不创建定时任务").bold()
            Text(verbatim: "仅预览，每天一次 · \(zone.identifier)")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Stepper("时 \(hour)", value: $hour, in: 0...23)
                Stepper("分 \(minute)", value: $minute, in: 0...59)
                Spacer()
                Button("重新试排") { reference = Date(); zone = .current }
            }
            if let times = try? AgentExtensionDemoPlan.upcoming(after: reference, timeZone: zone,
                                                               hour: hour, minute: minute) {
                ForEach(times, id: \.self) { date in
                    Text(verbatim: display(date)).font(.caption.monospacedDigit())
                }
            } else {
                Text("无法试排当前时间。未创建任务。").font(.caption)
            }
            Text("关闭窗口后此设置消失；不会写入扩展、提交日程、发送消息或记入费用。")
                .font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func display(_ date: Date) -> String {
        let format = DateFormatter()
        format.timeZone = zone
        format.locale = .current
        format.setLocalizedDateFormatFromTemplate("MMMdEEEEHHmm")
        return format.string(from: date)
    }
}
