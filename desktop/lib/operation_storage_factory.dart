import 'operation_storage.dart';
import 'operation_storage_io.dart'
    if (dart.library.html) 'operation_storage_web.dart';

OperationStorage createOperationStorage() => createPlatformOperationStorage();
