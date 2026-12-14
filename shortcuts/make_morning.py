# 產生「Isla 早安」捷徑（未簽名）。在 Mac 上用 `shortcuts sign` 簽名後才能匯入 iPhone。
import plistlib, sys, uuid

SITE = "https://lilith-assistant.netlify.app"
TEST = "--test" in sys.argv  # 測試版：不管時間、一天一次，只等 5 秒
OBJ = "￼"


def U():
    return str(uuid.uuid4()).upper()


def out(uid, name):
    return {"Type": "ActionOutput", "OutputUUID": uid, "OutputName": name}


def var(name, aggs=None):
    d = {"Type": "Variable", "VariableName": name}
    if aggs:
        d["Aggrandizements"] = aggs
    return d


def att(a):
    return {"Value": a, "WFSerializationType": "WFTextTokenAttachment"}


def tok(*parts):
    """parts: 文字或 attachment dict → WFTextTokenString（位置用 UTF-16 計算）"""
    s, rng = "", {}
    for p in parts:
        if isinstance(p, str):
            s += p
        else:
            pos = len(s.encode("utf-16-le")) // 2
            rng[f"{{{pos}, 1}}"] = p
            s += OBJ
    return {"Value": {"string": s, "attachmentsByRange": rng}, "WFSerializationType": "WFTextTokenString"}


def act(ident, **params):
    return {"WFWorkflowActionIdentifier": ident, "WFWorkflowActionParameters": params}


A = []
pw = var("密碼")

# 1. 密碼（匯入時會問）
t_pw = U()
A.append(act("is.workflow.actions.gettext", UUID=t_pw, WFTextActionText="請在這裡填網站密碼"))
A.append(act("is.workflow.actions.setvariable", WFVariableName="密碼", WFInput=att(out(t_pw, "Text"))))

# 2. 問伺服器：現在要不要跑（時間範圍、一天一次由伺服器判斷）
m = U()
A.append(act("is.workflow.actions.downloadurl", UUID=m, WFHTTPMethod="GET",
             WFURL=tok(f"{SITE}/api/morning?" + ("force=1&" if TEST else "") + "pw=", pw)))
go = U()
A.append(act("is.workflow.actions.getvalueforkey", UUID=go, WFInput=att(out(m, "Contents of URL")),
             WFDictionaryKey="go", WFGetDictionaryValueType="Value"))
g = U()
go_text = dict(out(go, "Dictionary Value"), Aggrandizements=[{"Type": "WFCoercionVariableAggrandizement",
                                                             "CoercionItemClass": "WFStringContentItem"}])
cond = {"WFCondition": 5, "WFConditionalActionString": "yes",
        "WFInput": {"Type": "Variable", "Variable": att(go_text)}}
A.append(act("is.workflow.actions.conditional", GroupingIdentifier=g, WFControlFlowMode=0, **cond,
             WFConditions={"Value": {"WFActionParameterFilterPrefix": 1, "WFActionParameterFilterTemplates": [cond]},
                           "WFSerializationType": "WFContentPredicateTableTemplate"}))
A.append(act("is.workflow.actions.exit"))
A.append(act("is.workflow.actions.conditional", GroupingIdentifier=g, WFControlFlowMode=2, UUID=U()))

# 3. 放起床歌，等 5 分鐘
pl = U()
A.append(act("is.workflow.actions.getvalueforkey", UUID=pl, WFInput=att(out(m, "Contents of URL")),
             WFDictionaryKey="url", WFGetDictionaryValueType="Value"))
A.append(act("is.workflow.actions.openurl", WFInput=att(out(pl, "Dictionary Value"))))
A.append(act("is.workflow.actions.delay", WFDelayTime=5 if TEST else 300))

# 4. 讀接下來的行事曆（伺服器會挑出今天的）
ev = U()
A.append(act("is.workflow.actions.getupcomingevents", UUID=ev, WFGetUpcomingItemCount=20))
r = U()
A.append(act("is.workflow.actions.repeat.each", GroupingIdentifier=r, WFControlFlowMode=0,
             WFInput=att(out(ev, "Upcoming Events"))))
item = lambda prop, fmt=None: var("Repeat Item", [{"Type": "WFPropertyVariableAggrandizement", "PropertyName": prop}]
                                + ([{"Type": "WFDateFormatVariableAggrandizement", "WFDateFormatStyle": "Custom",
                                     "WFDateFormat": fmt}] if fmt else []))
A.append(act("is.workflow.actions.gettext", UUID=U(),
             WFTextActionText=tok(item("Start Date", "yyyy-MM-dd HH:mm"), " ", item("Title"))))
rend = U()
A.append(act("is.workflow.actions.repeat.each", GroupingIdentifier=r, WFControlFlowMode=2, UUID=rend))
cb = U()
A.append(act("is.workflow.actions.text.combine", UUID=cb, WFTextSeparator="New Lines",
             text=att(out(rend, "Repeat Results"))))
enc = U()
A.append(act("is.workflow.actions.urlencode", UUID=enc, WFEncodeMode="Encode", WFInput=att(out(cb, "Combined Text"))))

# 5. 請她說今天要做的事
c = U()
A.append(act("is.workflow.actions.downloadurl", UUID=c, WFHTTPMethod="GET",
             WFURL=tok(f"{SITE}/api/chat?pw=", pw, "&brief=1&ctx=", out(enc, "URL Encoded Text"))))
txt = U()
A.append(act("is.workflow.actions.getvalueforkey", UUID=txt, WFInput=att(out(c, "Contents of URL")),
             WFDictionaryKey="text", WFGetDictionaryValueType="Value"))
A.append(act("is.workflow.actions.notification", WFNotificationActionTitle="Isla",
             WFNotificationActionBody=tok(out(txt, "Dictionary Value"))))
A.append(act("is.workflow.actions.speaktext", WFText=tok(out(txt, "Dictionary Value"))))

wf = {
    "WFWorkflowActions": A,
    "WFWorkflowClientVersion": "1146.14",
    "WFWorkflowMinimumClientVersion": 900,
    "WFWorkflowMinimumClientVersionString": "900",
    "WFWorkflowIcon": {"WFWorkflowIconStartColor": 2071128575, "WFWorkflowIconGlyphNumber": 59511},
    "WFWorkflowImportQuestions": [{"ActionIndex": 0, "Category": "Parameter", "DefaultValue": "",
                                   "ParameterKey": "WFTextActionText", "Text": "Isla 網站的密碼"}],
    "WFWorkflowInputContentItemClasses": [],
    "WFWorkflowOutputContentItemClasses": [],
    "WFWorkflowTypes": [],
    "WFWorkflowHasOutputFallback": False,
    "WFWorkflowHasShortcutInputVariables": False,
    "WFQuickActionSurfaces": [],
}
with open(sys.argv[1], "wb") as f:
    plistlib.dump(wf, f, fmt=plistlib.FMT_BINARY)
print("ok", len(A), "actions")
