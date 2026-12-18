// Compatibility re-export shell for the DSH catalog migrated into
// `app/lib/kernel/dsh/dsh_catalog.dart`.
//
// Existing imports (`import 'dsh_catalog.dart';`) remain zero-breakage during
// Phase 1 while new code should depend on `app/lib/kernel/` ports instead.
export '../kernel/dsh/dsh_catalog.dart';
