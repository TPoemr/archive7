class WindowsNamedPipeServer {
  WindowsNamedPipeServer(this.onMessage, {this.onError});

  final void Function(List<int>) onMessage;
  final void Function(String message)? onError;

  Future<void> start() async {}
  Future<void> close() async {}
}
