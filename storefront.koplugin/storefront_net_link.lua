--- Local link check shared by Storefront's silent background work.
--- Deliberately avoids NetworkMgr:isOnline(), whose DNS lookup blocks the UI thread.
--- A connection without working Internet is left for the background process to report.
return function(NetworkMgr)
    local state = false
    if type(NetworkMgr.isConnected) == "function" then
        state = NetworkMgr:isConnected()
    elseif type(NetworkMgr.isWifiOn) == "function" then
        state = NetworkMgr:isWifiOn()
    end
    return state == true or state == 1
end
