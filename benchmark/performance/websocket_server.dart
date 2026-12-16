import 'package:jet_server/jet_server.dart';

import 'http_server.dart' show respond;

Future<void> main(List<String> arguments) async {
  await JetServer(
    port: int.parse(arguments.single),
    handler: respond,
    webSocketHandler: (request) =>
        WebSocketUpgrade(onMessage: (socket, message) => socket.send(message)),
  ).serve();
}
