--!strict
-- The window half: "Open PR viewer" opens the block in a split on the right of
-- the focused pane, which it then follows (its directory picks the repository).
-- From the viewer itself it does nothing; from another pane of the tab it
-- replaces the tab's viewer with one that follows that pane.

local KIND = "pr-viewer.pr"

local function open_viewer(cx: WindowCx)
	local focused = cx.session:focused()
	local tab: number? = nil
	for _, pane in cx.session:panes() do
		if pane.pane == focused then
			tab = pane.tab
		end
	end
	for _, pane in cx.session:panes() do
		if pane.block == KIND and pane.tab == tab then
			if pane.pane == focused then
				return
			end
			cx.layout:close(pane.pane)
		end
	end
	local pane = if focused then cx.layout:split(focused, "right", { block = KIND, args = { tostring(focused) } }) else cx:new_block(KIND)
	if pane == nil then
		cx:toast("error", "PR Viewer is not loaded on this host", "Install the plugin where your panes run.")
	end
end

tern.command({ id = "open", title = "Open PR viewer", icon = "merge", run = open_viewer })

tern.bind("alt+shift+cmd+p", "plugin.pr-viewer.open")
