// DSH 0.3 moved the global model catalog from the session service to models.
// Negotiate the advertised public endpoint, never a guessed DSH version or
// fallback after an authorization error / real empty catalog.
export function modelCatalogEndpoint(gateway) {
  if (gateway?.has?.('models/catalog')) return 'models/catalog';
  if (gateway?.has?.('session/modelCatalog')) return 'session/modelCatalog';
  return null;
}
