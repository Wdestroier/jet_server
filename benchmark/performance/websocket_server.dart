import 'package:jet_server/jet_server.dart';

import 'http_server.dart' show respond;

void main(List<String> arguments) {
  JetServer(
    port: int.parse(arguments.single),
    handler: respond,
    webSocketHandler: (request) =>
        WebSocketUpgrade(onMessage: (socket, message) => socket.send(message)),
  ).serve();
}
