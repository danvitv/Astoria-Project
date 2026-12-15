import '../../../core/llm/transport/guarded_native_io_adapter.dart';

/// Image dispatch uses the shared native check after opening the connection.
typedef XaiImageIoAdapter = GuardedNativeIoAdapter;
