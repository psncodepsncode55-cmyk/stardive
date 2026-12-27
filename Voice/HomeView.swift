import GeminiAgent
import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var voice: VoiceController
    @State private var showingSettings = false

    var body: some View {
        VStack(spacing: 20) {
            HStack {
                Text("آمر").font(.largeTitle.bold())
                Spacer()
                Button("الإعدادات", systemImage: "gearshape") { showingSettings = true }
                    .labelStyle(.iconOnly)
                    .font(.title2)
            }
            .padding(.top, 24)

            Spacer()

            Button(action: voice.talk) {
                ZStack {
                    Circle().fill(color.gradient)
                    Circle().stroke(color.opacity(0.4), lineWidth: 6 + 60 * CGFloat(voice.level))
                    Image(systemName: symbol).font(.system(size: 64, weight: .semibold)).foregroundStyle(.white)
                }
                .frame(width: 190, height: 190)
            }
            .buttonStyle(.plain)
            .disabled(!voice.isRunning)
            .opacity(voice.isRunning ? 1 : 0.35)
            .accessibilityLabel("تكلم")

            Text(status).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
            if !voice.modelName.isEmpty { Text(voice.modelName).font(.footnote).foregroundStyle(.secondary) }

            VStack(alignment: .leading, spacing: 10) {
                if !voice.heard.isEmpty { Text(voice.heard).foregroundStyle(.secondary) }
                if !voice.answer.isEmpty { Text(voice.answer) }
                if !voice.problem.isEmpty { Text(voice.problem).foregroundStyle(.red) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer()

            if voice.isRunning, voice.state != .idle {
                Button("وقف الشغل", systemImage: "hand.raised.fill", action: voice.stopWork)
                    .buttonStyle(.bordered).tint(.orange).controlSize(.large)
            }
            Button {
                if voice.isRunning { voice.stop() } else { Task { await voice.start() } }
            } label: {
                Text(voice.isRunning ? "إطفاء" : voice.isStarting ? "يشتغل…" : "تشغيل")
                    .font(.title3.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(voice.isRunning ? .red : .blue)
            .disabled(voice.isStarting)
            .padding(.bottom, 20)
        }
        .padding(.horizontal, 24)
        .sheet(isPresented: $showingSettings) {
            SettingsView().environment(\.layoutDirection, .rightToLeft)
        }
        .onAppear { if !voice.hasKey { showingSettings = true } }
    }

    private var status: String {
        if !voice.note.isEmpty { return voice.note }
        guard voice.isRunning else { return "اضغط تشغيل، وبعدها تقدر تطلع من التطبيق." }
        return switch voice.state {
        case .idle: !voice.handsFree ? "جاهز. اضغط وتكلم."
            : voice.handsFreeWaits ? "صار أكثر من خطأ. اضغط وتكلم." : "أسمعك على طول. تكلم."
        case .listening: "أسمعك…"
        case .thinking: "أفكر…"
        case .acting: "أشتغل…"
        case .asking: "محتاج موافقتك"
        }
    }

    private var color: Color {
        switch voice.state {
        case .idle: .blue
        case .listening: .green
        case .thinking, .acting: .indigo
        case .asking: .orange
        }
    }

    private var symbol: String {
        switch voice.state {
        case .idle: "mic.fill"
        case .listening: "waveform"
        case .thinking: "ellipsis"
        case .acting: "hand.tap.fill"
        case .asking: "questionmark"
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var voice: VoiceController
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var checking = false
    @State private var result = ""
    @State private var removing: Job?

    private var key: String? {
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && value.utf8.allSatisfy { (33...126).contains($0) } ? value : nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if voice.hasKey { Label("المفتاح محفوظ", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                    SecureField(voice.hasKey ? "مفتاح جديد" : "الصق مفتاح Gemini", text: $draft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .privacySensitive()
                    Button(checking ? "أتأكد…" : "تأكد واحفظ") { Task { await save() } }
                        .disabled(key == nil || checking)
                    if !result.isEmpty { Text(result).font(.footnote) }
                    if voice.hasKey { Button("احذف المفتاح", role: .destructive) { voice.removeKey(); result = "" } }
                } header: {
                    Text("مفتاح Gemini")
                } footer: {
                    Text("ينحفظ في Keychain داخل هالآيفون بس.")
                }
                .disabled(voice.isRunning)

                Section {
                    Picker("الموديل", selection: $voice.options.model) {
                        Text("Live 1").tag(LiveModel.live1)
                        Text("Live 4").tag(LiveModel.live4)
                    }
                    Picker("الصوت", selection: $voice.options.voice) {
                        Text("الأصلي").tag("")
                        ForEach(LiveOptions.voices, id: \.self) { Text($0).tag($0) }
                    }
                } header: {
                    Text("الموديل والصوت")
                } footer: {
                    Text("Live 1 أحدث، بس حده المجاني قليل باليوم. إذا خلص، يكمل Live 4 بروحه ويرجع يجرب Live 1 بعدين. التغيير يشتغل من الأمر اللي بعده.")
                }

                Section {
                    if voice.jobs.isEmpty { Text("ما علمته شي للحين.").foregroundStyle(.secondary) }
                    ForEach(voice.jobs) { job in
                        DisclosureGroup(job.name) {
                            ForEach(Array(job.steps.enumerated()), id: \.offset) { index, step in
                                Text("\(index + 1). \(step)").font(.callout)
                            }
                            Button("احذفها", role: .destructive) { removing = job }
                        }
                    }
                } header: {
                    Text("اللي تعلمته")
                } footer: {
                    Text("سو الشغلة بالأوامر، وبعدها قول: «احفظ اللي سويناه باسم …». عشان تشغلها قول: «سو …». للتصحيح قول شنو الغلط و«عدلها». لا تعلمه كلمات سر، لأن الخطوات تنرسل لـGoogle.")
                }

                Section {
                    Toggle("يسمعني على طول", isOn: $voice.handsFree)
                } footer: {
                    Text("تكلم بأي وقت ومن أي تطبيق، بدون ضغط. يوقف مؤقتاً إذا الآيفون مقفل أو في تطبيق ثاني يشغل صوت؛ وقتها انقر ظهر الآيفون. أي كلام قريب من الآيفون ممكن ينرسل لـGoogle، فاضغط «إطفاء» إذا ما تحتاجه.")
                }

                Section("الكلام من أي تطبيق") {
                    Text("إعدادات الآيفون ← تسهيلات الاستخدام ← اللمس ← النقر على الخلف ← نقر مزدوج ← اختر «تكلم».")
                    Text("انقر ظهر الآيفون مرتين، انتظر الصوت، وتكلم. لما تسكت يبدأ. إذا نقرت مرتين وهو يشتغل، يوقف ويسمعك.")
                }

                Section {
                    Text("يسألك قبل الإرسال والنشر والدفع والحذف. ما يكتب كلمات السر.")
                } header: {
                    Text("الأمان والخصوصية")
                } footer: {
                    Text("صوتك وصورة الشاشة ينرسلون لـGoogle مع كل أمر. مع الخطة المجانية، Google ممكن تستخدمهم لتحسين منتجاتها. لا تستخدمه وشاشة خاصة مفتوحة.")
                }

                Section("السجل") {
                    if voice.log.isEmpty {
                        Text("فاضي").foregroundStyle(.secondary)
                    } else {
                        ShareLink("شارك السجل", item: voice.log.joined(separator: "\n"))
                        ForEach(Array(voice.log.suffix(60).enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption.monospaced())
                        }
                    }
                }
            }
            .navigationTitle("الإعدادات")
            .confirmationDialog("تحذف «\(removing?.name ?? "")»؟", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible, presenting: removing) { job in
                Button("احذفها", role: .destructive) { voice.removeJob(job) }
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("تم") { dismiss() } } }
        }
    }

    /// Asks Google whether the key works before keeping it. No audio or picture is sent.
    private func save() async {
        guard let key else { return }
        checking = true
        defer { checking = false }
        var request = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(LiveModel.live4.rawValue)")!, timeoutInterval: 10)
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        guard let (_, response) = try? await URLSession.shared.data(for: request), let status = (response as? HTTPURLResponse)?.statusCode else {
            result = "ما في اتصال بالإنترنت."
            return
        }
        guard status == 200 else {
            result = status == 429 ? "محاولات وايد. جرب بعد شوي." : "Google ما قبلت المفتاح (\(status))."
            return
        }
        result = voice.saveKey(key) ? "شغال، وانحفظ." : "ما قدرت أحفظ المفتاح."
        draft = ""
    }
}
