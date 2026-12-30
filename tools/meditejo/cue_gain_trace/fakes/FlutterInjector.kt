package io.flutter

object FlutterInjector {
    fun instance() = this
    fun flutterLoader() = this
    fun getLookupKeyForAsset(asset: String) = asset
}
