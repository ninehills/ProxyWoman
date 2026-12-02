import Darwin
import Foundation
import Localization
import NIOCore
import NIOPosix
import ProxyCore
import RulesEngine
import Testing
@testable import AppCore
@testable import ProxyWoman

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)), .productionChinese) struct PortBindRetryTests {
    private func makeIsolatedModel(port: Int, policy: PortBindRetryPolicy) throws -> (AppModel, URL) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("port-retry-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("root", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(
            at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let runtime = try AppRuntime.resolve(
            arguments: ["/app", IsolatedLaunch.rootArgument, root.path, IsolatedLaunch.portArgument, String(port)],
            environment: ["CFFIXED_USER_HOME": home.path],
            bundleIdentifier: "dev.pwapp.mac.port-retry-test",
            temporaryDirectories: [base],
            home: home)
        return (AppModel(runtime: runtime, portBindRetryPolicy: policy), base)
    }

    private func pollUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    @Test func singlePortAndRangeMessagesAreDistinctAndReadable() {
        #expect(
            AppModel.startFailureMessage(.portUnavailable, ports: 9090...9090, retryingIn: nil, timedOut: false)
                == "端口 9090 已被占用，代理未能启动。")
        #expect(
            AppModel.startFailureMessage(.portUnavailable, ports: 9090...9090, retryingIn: .seconds(4), timedOut: false)
                == "端口 9090 已被占用，4 秒后重试…")
        #expect(
            AppModel.startFailureMessage(.portUnavailable, ports: 9090...9090, retryingIn: nil, timedOut: true)
                == "端口 9090 持续被占用（已重试 10 分钟），已放弃启动。")

        #expect(
            AppModel.startFailureMessage(.portUnavailable, ports: 9090...9099, retryingIn: nil, timedOut: false)
                == "端口 9090–9099 均已被占用，代理未能启动。")
        #expect(
            AppModel.startFailureMessage(.portUnavailable, ports: 9090...9099, retryingIn: .seconds(10), timedOut: false)
                == "端口 9090–9099 均已被占用，10 秒后重试…")
        #expect(
            AppModel.startFailureMessage(.portUnavailable, ports: 9090...9099, retryingIn: nil, timedOut: true)
                == "端口 9090–9099 持续被占用（已重试 10 分钟），已放弃启动。")

        #expect(
            AppModel.startFailureMessage(.spoolBusy, ports: 9090...9090, retryingIn: .seconds(2), timedOut: false)
                == "另一个实例尚未退出，2 秒后重试…")
        #expect(
            AppModel.startFailureMessage(.spoolBusy, ports: 9090...9090, retryingIn: nil, timedOut: true)
                == "另一个实例持续占用缓存锁（已重试 10 分钟），已放弃启动。")

        #expect(AppModel.retryableStartFailure(ProxyServerError.portUnavailable) == .portUnavailable)
        #expect(AppModel.retryableStartFailure(OwnedFileError(.ioFailure, errno: EWOULDBLOCK)) == .spoolBusy)
        #expect(AppModel.retryableStartFailure(OwnedFileError(.ioFailure, errno: EACCES)) == nil)
    }

    @Test func retriesBusyPortUntilReleasedAndClearsError() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let blocker = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        let busyPort = try #require(blocker.localAddress?.port)
        let policy = PortBindRetryPolicy(
            initialDelay: .milliseconds(30), maxDelay: .milliseconds(100), maxTotalDuration: .seconds(5))
        let (model, base) = try makeIsolatedModel(port: busyPort, policy: policy)
        defer {
            model.shutdown()
            try? FileManager.default.removeItem(at: base)
        }

        await model.launch()
        #expect(model.listeningPort == nil)
        #expect(model.isRetryingPortBind)
        let retryingError = try #require(model.portError)
        #expect(retryingError.contains("端口 \(busyPort) 已被占用"))
        #expect(!retryingError.contains("\(busyPort)–\(busyPort)"))

        try await blocker.close().get()
        try await group.shutdownGracefully()

        try await pollUntil { model.listeningPort == busyPort && !model.isRetryingPortBind }
        #expect(model.listeningPort == busyPort)
        #expect(!model.isRetryingPortBind)
        #expect(model.portError == nil)
        #expect(model.lastError == nil)
    }

    @Test func givesUpAfterRetryDurationExpires() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let blocker = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        let busyPort = try #require(blocker.localAddress?.port)
        let policy = PortBindRetryPolicy(
            initialDelay: .milliseconds(25), maxDelay: .milliseconds(50), maxTotalDuration: .milliseconds(120))
        let (model, base) = try makeIsolatedModel(port: busyPort, policy: policy)
        do {
            await model.launch()
            #expect(model.isRetryingPortBind)

            try await pollUntil { !model.isRetryingPortBind }
            #expect(model.listeningPort == nil)
            #expect(!model.isRetryingPortBind)
            #expect(model.portError == "端口 \(busyPort) 持续被占用（已重试 10 分钟），已放弃启动。")
            #expect(model.lastError == model.portError)
        } catch {
            model.shutdown()
            try? await blocker.close().get()
            try? await group.shutdownGracefully()
            try? FileManager.default.removeItem(at: base)
            throw error
        }
        model.shutdown()
        try? await blocker.close().get()
        try? await group.shutdownGracefully()
        try? FileManager.default.removeItem(at: base)
    }

    @Test func switchingPortCancelsPendingRetryImmediately() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let blocker = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        let busyPort = try #require(blocker.localAddress?.port)
        let freeProbe = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        let freePort = try #require(freeProbe.localAddress?.port)
        try await freeProbe.close().get()

        let policy = PortBindRetryPolicy(
            initialDelay: .seconds(5), maxDelay: .seconds(10), maxTotalDuration: .seconds(60))
        let (model, base) = try makeIsolatedModel(port: busyPort, policy: policy)
        await model.launch()
        #expect(model.isRetryingPortBind)

        await model.setPort(freePort)
        #expect(model.listeningPort == freePort)
        #expect(!model.isRetryingPortBind)
        #expect(model.portError == nil)

        model.shutdown()
        try? await blocker.close().get()
        try? await group.shutdownGracefully()
        try? FileManager.default.removeItem(at: base)
    }
}
