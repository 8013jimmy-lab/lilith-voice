# 產生「Vesper 自動抓」捷徑（未簽名）：每輪把螢幕畫面給 Vesper 判斷下一步，叫 OPPO 做
import os, plistlib, sys
from make_greet import U, out, att, tok, act, as_text

BUNDLE = "com.tutayubanfan.isla"

def app_intent(name, uid, **params):
    return act(f"{BUNDLE}.{name}", UUID=uid,
               AppIntentDescriptor={"BundleIdentifier": BUNDLE, "Name": "Vesper", "AppIntentIdentifier": name},
               **params)

def cond(g, input_att, c, s):
    p = {"WFCondition": c, "WFInput": {"Type": "Variable", "Variable": input_att}, "WFConditionalActionString": s}
    return act("is.workflow.actions.conditional", GroupingIdentifier=g, WFControlFlowMode=0, UUID=U(), **p,
               WFConditions={"Value": {"WFActionParameterFilterPrefix": 1, "WFActionParameterFilterTemplates": [p]},
                             "WFSerializationType": "WFContentPredicateTableTemplate"})

def build():
    A = []
    rep = U()
    A.append(act("is.workflow.actions.repeat.count", GroupingIdentifier=rep, WFControlFlowMode=0, WFRepeatCount=200, UUID=U()))
    # Mac 的 shortcuts sign 不認得 Vesper App 的動作，所以這兩格用註解佔位，匯入後在 iPhone 上換成真的動作
    A.append(act("is.workflow.actions.comment", WFCommentActionText="👉 把這格換成「Vesper 看著回答」：文字 [AUTO]、念出來 關、回傳完整 JSON 開"))
    d = U()
    A.append(act("is.workflow.actions.detect.dictionary", UUID=d))
    t = U()
    A.append(act("is.workflow.actions.getvalueforkey", UUID=t, WFInput=att(out(d, "Dictionary")),
                 WFDictionaryKey="text", WFGetDictionaryValueType="Value"))
    g1 = U()
    A.append(cond(g1, att(as_text(out(t, "Dictionary Value"))), 99, "STOP"))
    A.append(act("is.workflow.actions.exit"))
    A.append(act("is.workflow.actions.conditional", GroupingIdentifier=g1, WFControlFlowMode=2, UUID=U()))
    a = U()
    A.append(act("is.workflow.actions.getvalueforkey", UUID=a, WFInput=att(out(d, "Dictionary")),
                 WFDictionaryKey="action", WFGetDictionaryValueType="Value"))
    g2 = U()
    A.append(cond(g2, att(as_text(out(a, "Dictionary Value"))), 4, "swipe"))
    c = U()
    A.append(act("is.workflow.actions.getvalueforkey", UUID=c, WFInput=att(out(d, "Dictionary")),
                 WFDictionaryKey="command", WFGetDictionaryValueType="Value"))
    A.append(act("is.workflow.actions.comment", WFCommentActionText="👉 把這格換成「Vesper 滑 Reels」：動作 = 上面那格的辭典值（command）"))
    A.append(act("is.workflow.actions.delay", WFDelayTime=4))
    A.append(act("is.workflow.actions.conditional", GroupingIdentifier=g2, WFControlFlowMode=1, UUID=U()))
    A.append(act("is.workflow.actions.delay", WFDelayTime=2))
    A.append(act("is.workflow.actions.conditional", GroupingIdentifier=g2, WFControlFlowMode=2, UUID=U()))
    A.append(act("is.workflow.actions.repeat.count", GroupingIdentifier=rep, WFControlFlowMode=2, UUID=U()))
    return {
        "WFWorkflowActions": A, "WFWorkflowClientVersion": "1146.14",
        "WFWorkflowMinimumClientVersion": 900, "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowIcon": {"WFWorkflowIconStartColor": 4282601983, "WFWorkflowIconGlyphNumber": 59511},
        "WFWorkflowImportQuestions": [], "WFWorkflowInputContentItemClasses": [],
        "WFWorkflowOutputContentItemClasses": [], "WFWorkflowTypes": [], "WFWorkflowHasOutputFallback": False,
        "WFWorkflowHasShortcutInputVariables": False, "WFQuickActionSurfaces": [],
    }

if __name__ == "__main__":
    d = sys.argv[1] if len(sys.argv) > 1 else "."
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, "Vesper 自動抓-unsigned.shortcut"), "wb") as f:
        plistlib.dump(build(), f, fmt=plistlib.FMT_BINARY)
    print("ok")
