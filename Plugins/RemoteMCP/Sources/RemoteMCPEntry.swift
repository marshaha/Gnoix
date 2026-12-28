//
//  RemoteMCPEntry.swift
//  RemoteMCP plugin entry point
//
//  宿主 ModulePluginLoader dlopen 后以 NSClassFromString(manifest.entryClass)
//  找到本类并调用 register()；这里把 MCP server 注册进 GnoixMCPRegistry，
//  宿主设置页随即显示完整控制台（makeControlView）。
//

import Foundation
import SwiftUI
import Combine
import GnoixPluginKit

@objc(RemoteMCPPluginEntry)
@MainActor
public final class RemoteMCPPluginEntry: NSObject, GnoixPluginEntryPoint {
    public static func register() {
        GnoixMCPRegistry.shared.registerPlugin(RemoteMCPProvider.shared)
        if UserDefaults.standard.bool(forKey: GnoixMCPRegistry.mcpEnabledKey) {
            RemoteMCPProvider.shared.start()
        }
    }
}

/// GnoixMCPProviding 适配层：转发到既有 GnoixMCPServer 单例。
@MainActor
final class RemoteMCPProvider: GnoixMCPProviding {
    static let shared = RemoteMCPProvider()

    private let server = GnoixMCPServer.shared
    private let stateSubject = PassthroughSubject<Void, Never>()
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        server.objectWillChange
            .sink { [weak self] _ in self?.stateSubject.send() }
            .store(in: &cancellables)
    }

    var isRunning: Bool { server.isRunning }
    var port: UInt16 { server.port }
    var stateChangedPublisher: AnyPublisher<Void, Never> { stateSubject.eraseToAnyPublisher() }

    func start() { server.start() }
    func stop() { server.stop() }

    func makeControlView() -> AnyView {
        AnyView(GnoixMCPControlView())
    }
}
