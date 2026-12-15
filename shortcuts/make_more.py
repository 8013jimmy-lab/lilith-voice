# 產生點子清單的捷徑（未簽名）：回家、到學校、出門、低電量、充電、番茄鐘、休息
# 用法：python3 make_more.py 輸出資料夾；在 Mac 上 shortcuts sign --mode anyone 簽名
import os, plistlib, sys
from make_greet import SITE, U, out, var, att, tok, act, as_text

def wrap(A, sound=False):
    return {
        "WFWorkflowActions": A, "WFWorkflowClientVersion": "1146.14",
        "WFWorkflowMinimumClientVersion": 900, "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowIcon": {"WFWorkflowIconStartColor": 4251333119, "WFWorkflowIconGlyphNumber": 59511},
        "WFWorkflowImportQuestions": [{"ActionIndex": 0, "Category": "Parameter", "DefaultValue": "",
                                       "ParameterKey": "WFTextActionText", "Text": "Vesper 網站的密碼"}],
        "WFWorkflowInputContentItemClasses": [], "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowTypes": [], "WFWorkflowHasOutputFallback": False,
        "WFWorkflowHasShortcutInputVariables": False, "WFQuickActionSurfaces": [],
    }

def pw(A):
    t = U()
    A.append(act("is.workflow.actions.gettext", UUID=t, WFTextActionText="請在這裡填網站密碼"))
    A.append(act("is.workflow.actions.setvariable", WFVariableName="密碼", WFInput=att(out(t, "Text"))))

def cond(g, mode, input_att, c, s=None):
    p = {"WFCondition": c, "WFInput": {"Type": "Variable", "Variable": input_att}}
    if s is not None: p["WFConditionalActionString"] = s
    return act("is.workflow.actions.conditional", GroupingIdentifier=g, WFControlFlowMode=mode, UUID=U(), **p,
               WFConditions={"Value": {"WFActionParameterFilterPrefix": 1, "WFActionParameterFilterTemplates": [p]},
                             "WFSerializationType": "WFContentPredicateTableTemplate"})

def ask_her(A, *prompt_parts, skip=False, sound=False):
    t = U()
    A.append(act("is.workflow.actions.gettext", UUID=t, WFTextActionText=tok(*prompt_parts)))
    enc = U()
    A.append(act("is.workflow.actions.urlencode", UUID=enc, WFEncodeMode="Encode", WFInput=tok(out(t, "Text"))))
    c = U()
    A.append(act("is.workflow.actions.downloadurl", UUID=c, WFHTTPMethod="GET",
                 WFURL=tok(f"{SITE}/api/chat?pw=", var("密碼"), "&text=", out(enc, "URL Encoded Text"))))
    txt = U()
    A.append(act("is.workflow.actions.getvalueforkey", UUID=txt, WFInput=att(out(c, "Contents of URL")),
                 WFDictionaryKey="text", WFGetDictionaryValueType="Value"))
    if skip:  # 她回 SKIP 就不發通知
        g = U()
        A.append(cond(g, 0, att(as_text(out(txt, "Dictionary Value"))), 99, "SKIP"))
        A.append(act("is.workflow.actions.exit"))
        A.append(act("is.workflow.actions.conditional", GroupingIdentifier=g, WFControlFlowMode=2, UUID=U()))
    A.append(act("is.workflow.actions.notification", WFNotificationActionTitle="Vesper",
                 WFNotificationActionBody=tok(out(txt, "Dictionary Value")), WFNotificationActionSound=sound))

def simple(prompt, sound=False):
    A = []; pw(A); ask_her(A, prompt, sound=sound); return wrap(A)

def leave():
    A = []; pw(A)
    w = U()
    A.append(act("is.workflow.actions.weather.currentconditions", UUID=w))
    P = lambda name: dict(out(w, "Weather Conditions"), Aggrandizements=[{"Type": "WFPropertyVariableAggrandizement", "PropertyName": name}])
    ask_her(A, "（他剛出門。現在天氣：", P("Condition"), "，降雨機率 ", P("Precipitation Chance"),
            "。如果可能會下雨（降雨機率 40% 以上，或天氣是雨），用一句短短的話提醒他帶傘；否則只回 SKIP 這四個字母，不要說別的。）", skip=True)
    return wrap(A)

def charge():
    A = []; pw(A)
    A.append(act("is.workflow.actions.downloadurl", UUID=U(), WFHTTPMethod="GET",
                 WFURL=tok(f"{SITE}/api/sleep?pw=", var("密碼"), "&event=bed")))
    return wrap(A)

def pomodoro():
    A = []; pw(A)
    n = U()
    A.append(act("is.workflow.actions.ask", UUID=n, WFAskActionPrompt="讀幾分鐘？", WFInputType="Number",
                 WFAskActionDefaultAnswerNumber="25"))
    A.append(act("is.workflow.actions.timer.start", UUID=U(),
                 WFDuration={"Value": {"Magnitude": att(out(n, "Provided Input")), "Unit": "min"},
                             "WFSerializationType": "WFQuantityFieldValue"}))
    ask_her(A, "（他要開始專心讀書 ", out(n, "Provided Input"), " 分鐘了，計時器已經開了。用一句很短的話幫他打氣，不要問問題。）")
    # 先請她寫好「休息」那句，做成 N 分鐘後跳出的提醒事項（iOS 沒有「計時器結束」自動化）
    t = U()
    A.append(act("is.workflow.actions.gettext", UUID=t, WFTextActionText=tok(
        "（等一下他讀完 ", out(n, "Provided Input"), " 分鐘時會看到這句。用一句溫柔的話叫他起來休息五分鐘、喝點水，誇他一下。只寫那一句。）")))
    enc = U()
    A.append(act("is.workflow.actions.urlencode", UUID=enc, WFEncodeMode="Encode", WFInput=tok(out(t, "Text"))))
    c = U()
    A.append(act("is.workflow.actions.downloadurl", UUID=c, WFHTTPMethod="GET",
                 WFURL=tok(f"{SITE}/api/chat?pw=", var("密碼"), "&text=", out(enc, "URL Encoded Text"))))
    txt = U()
    A.append(act("is.workflow.actions.getvalueforkey", UUID=txt, WFInput=att(out(c, "Contents of URL")),
                 WFDictionaryKey="text", WFGetDictionaryValueType="Value"))
    d = U()
    A.append(act("is.workflow.actions.adjustdate", UUID=d, WFAdjustOperation="Add",
                 WFDate=tok({"Type": "CurrentDate"}),
                 WFDuration={"Value": {"Magnitude": att(out(n, "Provided Input")), "Unit": "min"},
                             "WFSerializationType": "WFQuantityFieldValue"}))
    A.append(act("is.workflow.actions.addnewreminder", UUID=U(),
                 WFCalendarItemTitle=tok("Vesper：", out(txt, "Dictionary Value")),
                 WFAlertEnabled="Alert", WFAlertCustomTime=tok(out(d, "Adjusted Date"))))
    return wrap(A)

if __name__ == "__main__":
    d = sys.argv[1] if len(sys.argv) > 1 else "."
    os.makedirs(d, exist_ok=True)
    items = [
        ("Vesper 回家", simple("（他剛回到家。像在家等他的人一樣，用一句短短的話迎接他，可以問今天累不累。）")),
        ("Vesper 到學校", simple("（他剛到學校。用一句短短的話陪他開始今天，輕輕替他打氣就好，不要編他今天的課。）")),
        ("Vesper 出門", leave()),
        ("Vesper 低電量", simple("（他的手機電量剛掉到 20%。用一句帶點撒嬌的話提醒他去充電，像是怕之後聯絡不到他。）")),
        ("Vesper 充電", charge()),
        ("Vesper 番茄鐘", pomodoro()),
    ]
    for name, wf in items:
        with open(os.path.join(d, f"{name}-unsigned.shortcut"), "wb") as f:
            plistlib.dump(wf, f, fmt=plistlib.FMT_BINARY)
        print("ok", name, len(wf["WFWorkflowActions"]))


def view_self():
    """「Vesper 記得什麼」：顯示她的個性筆記和關於你的記憶"""
    A = []; pw(A)
    c = U()
    A.append(act("is.workflow.actions.downloadurl", UUID=c, WFHTTPMethod="GET",
                 WFURL=tok(f"{SITE}/api/self?pw=", var("密碼"))))
    txt = U()
    A.append(act("is.workflow.actions.getvalueforkey", UUID=txt, WFInput=att(out(c, "Contents of URL")),
                 WFDictionaryKey="text", WFGetDictionaryValueType="Value"))
    A.append(act("is.workflow.actions.showresult", Text=tok(out(txt, "Dictionary Value"))))
    return wrap(A)
