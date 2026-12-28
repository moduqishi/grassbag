import 'agent_kernel_port.dart';
import 'dsh/dsh_kernel_adapter.dart';
import 'hermes/hermes_kernel_adapter.dart';

/// Canonical default kernel identifier (`dsh`).
const String kDefaultKernelId = 'dsh';

/// Canonical remote Hermes kernel identifier (`hermes`).
const String kHermesKernelId = 'hermes';

/// Default active [AgentKernelPort] adapter binding for the App.
///
/// UI views, shared services, and state logic program strictly against the
/// [AgentKernelPort] contract (via `state.kernel`, [KernelRegistry], or
/// [kDefaultAgentKernel]) without importing concrete kernel adapter directories.
const AgentKernelPort kDefaultAgentKernel = DshKernelAdapter.instance;

/// Composition-root registry mapping host `kernelId` values to concrete
/// [AgentKernelPort] implementations.
///
/// Built-in defaults:
/// - `'dsh'` -> [DshKernelAdapter.instance] (local + remote)
/// - `'hermes'` -> [HermesKernelAdapter.instance] (strictly remote only)
///
/// Additional adapters (or test fakes) register via [register] without leaking
/// concrete adapter imports outside `app/lib/kernel/`.
class KernelRegistry {
  KernelRegistry._();

  static final Map<String, AgentKernelPort> _adapters =
      <String, AgentKernelPort>{
    kDefaultKernelId: DshKernelAdapter.instance,
    kHermesKernelId: HermesKernelAdapter.instance,
  };

  /// Normalizes a raw `kernelId` string to lowercase trimmed form, defaulting
  /// to [kDefaultKernelId] (`'dsh'`) when null or blank.
  static String normalizeKernelId(String? raw) {
    final trimmed = raw?.trim().toLowerCase() ?? '';
    return trimmed.isEmpty ? kDefaultKernelId : trimmed;
  }

  /// Returns the default fallback [AgentKernelPort] (`'dsh'`).
  static AgentKernelPort get defaultKernel =>
      _adapters[kDefaultKernelId] ?? kDefaultAgentKernel;

  /// Resolves the [AgentKernelPort] registered for [kernelId], gracefully
  /// falling back to [defaultKernel] when [kernelId] is null, blank, or unknown.
  static AgentKernelPort resolve(String? kernelId) {
    final normalized = normalizeKernelId(kernelId);
    return _adapters[normalized] ?? defaultKernel;
  }

  /// Returns true when an adapter is explicitly registered for [kernelId].
  static bool isRegistered(String? kernelId) {
    final normalized = normalizeKernelId(kernelId);
    return _adapters.containsKey(normalized);
  }

  /// Unmodifiable snapshot of all currently registered kernel IDs.
  static List<String> get registeredKernelIds =>
      List<String>.unmodifiable(_adapters.keys);

  /// Unmodifiable snapshot of all registered adapters available for remote hosts.
  static List<AgentKernelPort> get remoteAdapters =>
      List<AgentKernelPort>.unmodifiable(_adapters.values);

  /// Unmodifiable snapshot of registered adapters permitted for local container mode.
  ///
  /// Strictly filters out any remote-only kernel (such as `'hermes'`).
  static List<AgentKernelPort> get localAdapters =>
      List<AgentKernelPort>.unmodifiable(
        _adapters.values.where(
          (a) => isLocalKernelAllowed(a.descriptor.kernelId),
        ),
      );

  /// Registers (or replaces) the [AgentKernelPort] bound to [kernelId]
  /// (defaults to `adapter.descriptor.kernelId`).
  static void register(AgentKernelPort adapter, {String? kernelId}) {
    final key = normalizeKernelId(kernelId ?? adapter.descriptor.kernelId);
    _adapters[key] = adapter;
  }

  /// Removes a previously registered custom kernel adapter.
  ///
  /// Built-in kernels (`'dsh'` and `'hermes'`) are restored to their canonical
  /// singletons rather than left absent so [resolve] always has valid bindings.
  static void unregister(String kernelId) {
    final key = normalizeKernelId(kernelId);
    if (key == kDefaultKernelId) {
      _adapters[kDefaultKernelId] = DshKernelAdapter.instance;
      return;
    }
    if (key == kHermesKernelId) {
      _adapters[kHermesKernelId] = HermesKernelAdapter.instance;
      return;
    }
    _adapters.remove(key);
  }

  /// Static guard checking whether [kernelId] is allowed to run in local
  /// container mode (`ManagedHost.isLocal == true`).
  ///
  /// Reads `resolve(kernelId).descriptor.supportsLocalContainer` and explicitly
  /// enforces the permanent invariant that `'hermes'` is NEVER permitted in
  /// local container mode.
  static bool isLocalKernelAllowed(String kernelId) {
    final normalized = normalizeKernelId(kernelId);
    if (normalized == kHermesKernelId) {
      return false;
    }
    return resolve(normalized).descriptor.supportsLocalContainer;
  }

  /// Restores the registry to its clean built-in defaults for isolated tests.
  static void resetForTest() {
    _adapters
      ..clear()
      ..[kDefaultKernelId] = DshKernelAdapter.instance
      ..[kHermesKernelId] = HermesKernelAdapter.instance;
  }
}
