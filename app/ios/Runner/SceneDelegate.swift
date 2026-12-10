import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    for ctx in connectionOptions.urlContexts {
      GrassBagIosBridge.shared.handleIncomingURL(ctx.url)
    }
    super.scene(scene, willConnectTo: session, options: connectionOptions)
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    for ctx in URLContexts {
      GrassBagIosBridge.shared.handleIncomingURL(ctx.url)
    }
    super.scene(scene, openURLContexts: URLContexts)
  }
}
