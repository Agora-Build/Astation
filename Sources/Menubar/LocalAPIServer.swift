import Foundation
import NIO
import NIOHTTP1

/// Serves `LocalControlAPI` on this Mac's loopback address. It runs only when the app is started with a token file.
final class LocalAPIServer {
    private let api: LocalControlAPI
    private var group: EventLoopGroup?
    private var channel: Channel?

    init(api: LocalControlAPI) { self.api = api }

    var address: SocketAddress? { channel?.localAddress }

    func start(port: Int = 8080) throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        do {
            channel = try ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.backlog, value: 256)
                .serverChannelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)
                .childChannelInitializer { [api] channel in
                    channel.pipeline.configureHTTPServerPipeline().flatMap {
                        channel.pipeline.addHandler(LocalAPIHandler(api: api))
                    }
                }
                .bind(host: "127.0.0.1", port: port).wait()
        } catch {
            try? group.syncShutdownGracefully()
            throw error
        }
        self.group = group
    }

    func stop() {
        channel?.close(promise: nil)
        try? group?.syncShutdownGracefully()
        channel = nil
        group = nil
    }
}

private final class LocalAPIHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    private let api: LocalControlAPI
    private var request: HTTPRequestHead?
    private var body = Data()
    private var responding = false

    init(api: LocalControlAPI) { self.api = api }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !responding else { return }
        switch unwrapInboundIn(data) {
        case .head(let request):
            guard self.request == nil else { respond(.error("invalid_request", status: .badRequest), context: context); return }
            guard request.uri.hasPrefix("/api/v1/") else {
                respond(.error("not_found", status: .notFound), context: context); return
            }
            guard api.key.authorizes(request) else {
                respond(.error("unauthorized", status: .unauthorized), context: context); return
            }
            if request.method == .POST, request.headers["content-type"] != ["application/json"] {
                respond(.error("json_required", status: .unsupportedMediaType), context: context); return
            }
            self.request = request
        case .body(var buffer):
            guard body.count + buffer.readableBytes <= LocalControlAPI.maximumBody else {
                respond(.error("body_too_large", status: .payloadTooLarge), context: context); return
            }
            body.append(contentsOf: buffer.readBytes(length: buffer.readableBytes) ?? [])
        case .end:
            guard let request else { return }
            responding = true
            let api = self.api, body = self.body
            let channel = context.channel
            DispatchQueue.main.async {
                let response = api.handle(method: request.method, path: request.uri, body: body)
                channel.eventLoop.execute { self.write(response, channel: channel) }
            }
        }
    }

    private func respond(_ response: LocalAPIResponse, context: ChannelHandlerContext) {
        responding = true
        write(response, channel: context.channel)
    }

    private func write(_ response: LocalAPIResponse, channel: Channel) {
        let headers = HTTPHeaders([("content-type", "application/json"), ("content-length", String(response.body.count)),
                                   ("cache-control", "no-store"), ("connection", "close"), ("x-content-type-options", "nosniff")])
        channel.write(HTTPServerResponsePart.head(HTTPResponseHead(version: .http1_1, status: response.status, headers: headers)), promise: nil)
        var buffer = channel.allocator.buffer(capacity: response.body.count)
        buffer.writeBytes(response.body)
        channel.write(HTTPServerResponsePart.body(.byteBuffer(buffer)), promise: nil)
        channel.writeAndFlush(HTTPServerResponsePart.end(nil)).whenComplete { _ in channel.close(promise: nil) }
    }
}
