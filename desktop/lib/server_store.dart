import 'server_store_io.dart' if (dart.library.html) 'server_store_web.dart';

/// The address saved on this phone. Null when this client does not keep one.
Future<String?> readSavedServerAddress() => readSavedServerAddressImpl();

/// Saves only the server URL. The session token is not written here.
Future<void> writeSavedServerAddress(String address) =>
    writeSavedServerAddressImpl(address);
