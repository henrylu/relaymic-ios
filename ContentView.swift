import SwiftUI

struct ContentView: View {
    @ObservedObject var client: RelayMicClient
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("Mac 接收端地址", text: $client.server)
                        .textContentType(.URL)
                        .keyboardType(.URL)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                } header: {
                    Text("接收端")
                } footer: {
                    Text("格式：https://192.168.2.19:7420，必须与 Mac 在同一网络。")
                }

                Section {
                    Button(client.isRecording ? "停止录音" : "开始录音") {
                        if client.isRecording { client.stop() } else { client.start() }
                    }
                    .frame(maxWidth: .infinity)
                    .buttonStyle(.borderedProminent)
                    .tint(client.isRecording ? .red : .blue)

                    Label(client.status, systemImage: client.isRecording ? "mic.fill" : "mic.slash")
                        .font(.headline)

                    if !client.message.isEmpty {
                        Text(client.message)
                            .foregroundStyle(.secondary)
                    }

                    if !client.audioConfigNote.isEmpty {
                        Text("音频配置：\(client.audioConfigNote)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                if client.isRecording && !client.receivers.isEmpty {
                    Section("发现的接收端") {
                        ForEach(client.receivers, id: \.self) { receiver in
                            Text(receiver)
                                .font(.footnote)
                                .lineLimit(1)
                        }
                    }
                }

                Section {
                    Link("打开证书安装说明", destination: URL(string: client.server + "/ca") ?? URL(string: "https://192.168.2.19:7420/ca")!)
                } footer: {
                    Text("首次连接前，请先在 Safari 中打开接收端的 /ca 页面，安装并完全信任 RelayMic Local CA。")
                }

                Section("锁屏使用") {
                    Text("开始录音后可以按侧边键锁屏。App 使用后台音频模式持续采集并发送麦克风声音。")
                    Text("如果接到电话、Siri 或其它 App 抢占麦克风，系统会暂时中断录音；结束后 App 会自动尝试恢复。")
                    Text("免费个人签名安装的 App 每 7 天需要重新签名。")
                }
            }
            .navigationTitle("RelayMic")
            .onChange(of: scenePhase) { phase in
                if phase == .active { client.resumeFromBackground() }
            }
        }
    }
}
