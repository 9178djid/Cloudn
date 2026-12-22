/* Cloudn TG 核心 shim：只导出接口版本号。
 *
 * 本体（TGCoreLoader）加载 dylib 后先读这个版本号，与它支持的版本
 * 对得上才启用原生下载；对不上就回退网页版。接口（导出的 tdjson
 * 符号集合与 JSON 用法）不变时不要升版本号，旧 dylib 才能跨 App
 * 版本复用；接口真变了才升，并同步改 TGCoreLoader.supportedInterfaceVersion。
 */
__attribute__((visibility("default")))
int cloudn_tgcore_version(void) {
    return 1;
}
