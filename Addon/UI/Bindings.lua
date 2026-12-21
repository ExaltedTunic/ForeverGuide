-- Bindings: key binding declarations (fix pass 20; secure
-- route corrected in fix pass 22). The bindings declared in
-- Bindings.xml are CLICK bindings: the binding system itself
-- performs the click on the Viewer's named secure action
-- buttons, which is the documented secure route for driving a
-- SecureActionButtonTemplate button from the keyboard. Fix
-- pass 20 instead shipped Lua handler bindings whose handlers
-- called the secure buttons' Click method from insecure code; a
-- programmatic click carries no hardware-event trust, so the
-- protected action could not execute, the same defect that
-- killed the fp21 action prompt. There are deliberately no
-- handler functions here: this module only supplies the
-- display-name globals the key bindings UI reads for the
-- CLICK binding names.

local _, FG = ...
local Bindings = {}
FG.Bindings = Bindings

_G.BINDING_HEADER_FOREVERGUIDE = "ForeverGuide"
_G["BINDING_NAME_CLICK ForeverGuideSecureTargetBtn:LeftButton"] =
  "Target current step NPC"
_G["BINDING_NAME_CLICK ForeverGuideSecureItemBtn:LeftButton"] =
  "Use current step quest item"

return Bindings
