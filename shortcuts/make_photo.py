# 產生「傳給 Vesper」分享捷徑（未簽名）：相簿 → 分享 → 傳給 Vesper，她看照片後回你一句。
# 用法：python3 make_photo.py 輸出資料夾 ；在 Mac 上 shortcuts sign 後匯入。密碼匯入時才問。
import os, plistlib, sys
sys.path.insert(0, os.path.dirname(__file__))
from make_greet import U, out, var, att, tok, act, SITE

def build():
    A = []
    t_pw = U()
    A.append(act("is.workflow.actions.gettext", UUID=t_pw, WFTextActionText="請在這裡填網站密碼"))
    A.append(act("is.workflow.actions.setvariable", WFVariableName="密碼", WFInput=att(out(t_pw, "Text"))))
    # 分享進來的照片 → 縮到寬 1024 → JPEG → Base64（不換行）
    rs = U()
    A.append(act("is.workflow.actions.image.resize", UUID=rs, WFImageResizeWidth="1024",
                 WFImage=att({"Type": "ExtensionInput"})))
    cv = U()
    A.append(act("is.workflow.actions.image.convert", UUID=cv, WFImageFormat="JPEG",
                 WFImageCompressionQuality=0.7, WFImagePreserveMetadata=False,
                 WFInput=att(out(rs, "Resized Image"))))
    b64 = U()
    A.append(act("is.workflow.actions.base64encode", UUID=b64, WFEncodeMode="Encode",
                 WFBase64LineBreakMode="None", WFInput=att(out(cv, "Converted Image"))))
    ask = U()
    A.append(act("is.workflow.actions.ask", UUID=ask, WFAskActionPrompt="想跟她說什麼？",
                 WFInputType="Text", WFAskActionDefaultAnswer="你看這張"))
    def field(k, v):
        return {"WFItemType": 0, "WFKey": tok(k), "WFValue": tok(v)}
    c = U()
    A.append(act("is.workflow.actions.downloadurl", UUID=c, WFHTTPMethod="POST", WFHTTPBodyType="Json",
                 WFURL=tok(f"{SITE}/api/chat?pw=", var("密碼")),
                 WFJSONValues={"Value": {"WFDictionaryFieldValueItems": [
                     field("text", out(ask, "Provided Input")),
                     field("image", out(b64, "Base64 Encoded")),
                 ]}, "WFSerializationType": "WFDictionaryFieldValue"}))
    txt = U()
    A.append(act("is.workflow.actions.getvalueforkey", UUID=txt, WFInput=att(out(c, "Contents of URL")),
                 WFDictionaryKey="text", WFGetDictionaryValueType="Value"))
    A.append(act("is.workflow.actions.notification", WFNotificationActionTitle="Vesper",
                 WFNotificationActionBody=tok(out(txt, "Dictionary Value")), WFNotificationActionSound=False))
    return {
        "WFWorkflowActions": A,
        "WFWorkflowClientVersion": "1146.14",
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowIcon": {"WFWorkflowIconStartColor": 4251333119, "WFWorkflowIconGlyphNumber": 59511},
        "WFWorkflowImportQuestions": [{"ActionIndex": 0, "Category": "Parameter", "DefaultValue": "",
                                       "ParameterKey": "WFTextActionText", "Text": "Vesper 網站的密碼"}],
        "WFWorkflowInputContentItemClasses": ["WFImageContentItem"],
        "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowTypes": ["ActionExtension"],
        "WFWorkflowHasOutputFallback": False,
        "WFWorkflowHasShortcutInputVariables": True,
        "WFQuickActionSurfaces": [],
    }

if __name__ == "__main__":
    d = sys.argv[1] if len(sys.argv) > 1 else "."
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, "傳給 Vesper-unsigned.shortcut"), "wb") as f:
        plistlib.dump(build(), f, fmt=plistlib.FMT_BINARY)
    print("ok")
