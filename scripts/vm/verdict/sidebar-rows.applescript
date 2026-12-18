-- The main window's sidebar rows as "x,y" screen points (row centre, 60 pt in), one per line:
-- the first outline found under the window (the sidebar's system list). Used by perf.sh.
on findOutline(e, depth)
	tell application "System Events"
		if role of e is "AXOutline" then return e
		if depth > 7 then return missing value
		repeat with c in UI elements of e
			set found to my findOutline(c, depth + 1)
			if found is not missing value then return found
		end repeat
	end tell
	return missing value
end findOutline
on run argv
	set pid to (item 1 of argv) as integer
	tell application "System Events"
		set w to first window of (first process whose unix id is pid) whose subrole is "AXStandardWindow"
		set o to my findOutline(w, 0)
		set out to ""
		repeat with r in rows of o
			try
				set {x, y} to position of r
				set {rw, rh} to size of r
				if rh > 29 then set out to out & ((x + 60) as integer) & "," & ((y + rh / 2) as integer) & linefeed
			end try
		end repeat
	end tell
	return out
end run
