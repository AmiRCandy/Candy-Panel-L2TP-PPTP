local DB = require "utils.db"
local cjson = require "cjson"
local os = require "os"
local io = require "io"

local installcommands = {
    "apt update && apt upgrade -y",
    "apt install -y strongswan xl2tpd ppp lsof pptpd",
    "sysctl -w net.ipv4.ip_forward=1",
    "echo 1 > /proc/sys/net/ipv4/ip_forward",
    "iptables -t nat -A POSTROUTING -o eth0 -j MASQUERADE",
    "ufw allow 1723/tcp",
    "ufw allow proto 47",
    "ufw allow 500/udp",
    "ufw allow 4500/udp",
    "ufw allow 1701/udp",
    "systemctl restart pptpd",
    "systemctl restart xl2tpd",
    "systemctl restart strongswan",
    "systemctl enable pptpd",
    "systemctl enable xl2tpd",
    "systemctl enable strongswan"
}

-- IPSec configuration
local ipsec_conf = [[
config setup
    charondebug="all"

conn %default
    keyexchange=ikev1
    authby=secret
    ike=aes256-sha1-modp1024
    esp=aes256-sha1
    keylife=8h
    rekey=yes
    left=%any
    leftid=@vpnserver
    leftfirewall=yes
    right=%any
    rightauth=psk
    rightdns=8.8.8.8,8.8.4.4
    auto=add

conn L2TP-PSK
    keyexchange=ikev1
    leftsubnet=0.0.0.0/0
    type=transport
    authby=secret
    auto=add
]]

-- L2TP configuration
local xl2tpd_conf = [[
[global]
port = 1701

[lns default]
ip range = 10.0.0.10-10.0.0.100
local ip = 10.0.0.1
require chap = yes
refuse pap = yes
require authentication = yes
name = L2TPServer
ppp debug = yes
pppoptfile = /etc/ppp/options.xl2tpd
length bit = yes
]]

-- L2TP PPP options
local options_xl2tpd = [[
require-mschap-v2
ms-dns 8.8.8.8
ms-dns 8.8.4.4
auth
mtu 1200
mru 1200
lock
noccp
proxyarp
debug
]]

-- PPTP configuration
local pptpd_conf = [[
localip 192.168.0.1
remoteip 192.168.0.100-200
]]

-- PPTP PPP options
local options_pptpd = [[
ms-dns 8.8.8.8
ms-dns 8.8.4.4
]]

local CandyPanel = {}
CandyPanel.__index = CandyPanel

function CandyPanel:new()
    local self = setmetatable({}, CandyPanel)
    self.db = DB:new("Candy-Panel-PPTP-L2TP.db")
    return self
end

-- Helper function to execute commands safely
local function executeCommand(cmd)
    print("Executing: " .. cmd)
    local result = os.execute(cmd)
    
    -- Handle different Lua versions' os.execute return values
    local success = false
    if type(result) == "number" then
        success = (result == 0)
    elseif type(result) == "boolean" then
        success = result
    else
        success = (result ~= nil)
    end
    
    if not success then
        error("Command failed: " .. cmd .. " (result: " .. tostring(result) .. ")")
    end
    
    print("Success: " .. cmd)
    return true
end

function CandyPanel:_reloadVPN()
    print("Reloading VPN services...")
    local success, err = pcall(function()
        executeCommand("systemctl restart pptpd")
        executeCommand("systemctl restart xl2tpd") 
        executeCommand("systemctl restart strongswan")
    end)
    
    if not success then
        print("Failed to reload VPN services: " .. err)
        return false, "Failed to reload VPN services"
    end
    return true, "VPN services reloaded successfully"
end

function CandyPanel:_mapPPPs()
    local f = io.open("/var/log/ppp.log", "r")
    if not f then return end

    for line in f:lines() do
        local iface, user = line:match("(%S+) connected to .- as (%S+)")
        if iface and user then
            self.db:query("UPDATE clients SET ppp_iface = ? WHERE username = ?", { iface, user })
        end
    end

    f:close()
end

function CandyPanel:updateTraffic()
    local f = io.open("/proc/net/dev", "r")
    if not f then return false, "Cannot read /proc/net/dev" end
    local iface_traffic = {}
    for line in f:lines() do
        local iface, rx, tx = line:match("(%S+):%s*(%d+)%s+%d+%s+%d+%s+%d+%s+%d+%s+%d+%s+%d+%s+(%d+)")
        if iface and iface:match("^ppp") then
            iface_traffic[iface] = { rx = tonumber(rx), tx = tonumber(tx) }
        end
    end
    f:close()
    return iface_traffic
end

function CandyPanel:InstallCandyPanel(psk)
    print("Starting installation of PPTP and L2TP VPN...")
    if not self.db:has('settings', { key = 'install', value = '0' }) then
        print("Candy Panel is already installed.")
        return false, "Candy Panel is already installed"
    end
    
    local success, err = pcall(function()
        for _, cmd in ipairs(installcommands) do
            executeCommand(cmd)
        end

        local function writeFile(path, content)
            local f = io.open(path, "w")
            if not f then error("Cannot open " .. path) end
            f:write(content)
            f:close()
        end

        writeFile("/etc/ipsec.conf", ipsec_conf)
        writeFile("/etc/xl2tpd/xl2tpd.conf", xl2tpd_conf)
        writeFile("/etc/ppp/options.xl2tpd", options_xl2tpd)
        writeFile("/etc/pptpd.conf", pptpd_conf)
        writeFile("/etc/ppp/options.pptpd", options_pptpd)

        local psk_file = io.open("/etc/ipsec.secrets", "w")
        if not psk_file then error("Cannot open /etc/ipsec.secrets") end
        psk_file:write(': PSK "' .. psk .. '"\n')
        psk_file:close()
    end)
    
    if not success then
        print("Installation failed: " .. err)
        return false, "Installation failed: " .. err
    end
    
    self.db:query("UPDATE settings SET value = '1' WHERE key = 'install'")
    self.db:query("UPDATE settings SET value = '" .. psk .. "' WHERE key = 'l2tp_psk'")
    print("Installation finished. PPTP and L2TP/IPsec servers are installed.")
    return true, "Installation successful"
end

function CandyPanel:getDashboardData()
    -- Get memory info from /proc/meminfo
    local meminfo_handle = io.popen("cat /proc/meminfo 2>/dev/null")
    local meminfo = meminfo_handle and meminfo_handle:read("*a") or ""
    if meminfo_handle then meminfo_handle:close() end
    
    local total_mem = tonumber(meminfo:match("MemTotal:%s*(%d+)")) or 0
    local free_mem = tonumber(meminfo:match("MemFree:%s*(%d+)")) or 0
    local available_mem = tonumber(meminfo:match("MemAvailable:%s*(%d+)")) or free_mem
    local used_mem = total_mem - available_mem
    local mem_percent = total_mem > 0 and (used_mem / total_mem * 100) or 0
    
    -- Get CPU usage (idle percentage) - improved method
    local cpu_handle = io.popen("grep 'cpu ' /proc/stat 2>/dev/null")
    local cpu_line = cpu_handle and cpu_handle:read("*l") or ""
    if cpu_handle then cpu_handle:close() end
    
    local cpu_usage = 0
    if cpu_line ~= "" then
        local user, nice, system, idle = cpu_line:match("cpu%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)")
        if user and nice and system and idle then
            local total = tonumber(user) + tonumber(nice) + tonumber(system) + tonumber(idle)
            cpu_usage = total > 0 and ((total - tonumber(idle)) / total * 100) or 0
        end
    end
    
    -- Detect network interface dynamically
    local interface_handle = io.popen("ip route | grep default | awk '{print $5}' | head -n1 2>/dev/null")
    local network_interface = interface_handle and interface_handle:read("*l") or "eth0"
    if interface_handle then interface_handle:close() end
    
    -- Get network stats
    local net_download = 0
    local net_upload = 0
    local net_handle = io.popen("cat /proc/net/dev 2>/dev/null | grep " .. network_interface)
    if net_handle then
        local net_line = net_handle:read("*l")
        if net_line then
            local rx, tx = net_line:match("%S+:%s*(%d+)%s+%d+%s+%d+%s+%d+%s+%d+%s+%d+%s+%d+%s+%d+%s+(%d+)")
            net_download = tonumber(rx) or 0
            net_upload = tonumber(tx) or 0
        end
        net_handle:close()
    end
    
    local data = {
        clients = self.db:select('clients') or {},
        settings = self.db:select('settings') or {},
        server_stats = {
            memory = {
                total = total_mem,
                used = used_mem,
                percent = mem_percent
            },
            cpu = cpu_usage,
            network = {
                download = net_download,
                upload = net_upload
            }
        }
    }
    return data
end

function CandyPanel:changeSetting(key, value)
    local success, err = pcall(function()
        self.db:query("UPDATE settings SET value = ? WHERE key = ?", { value, key })
    end)
    if not success then
        print("Failed to change setting: " .. err)
        return false, "Failed to change setting"
    end
    return true, "Setting changed successfully"
end

function CandyPanel:newUser(username, password, traffic, expire)
    if not username or not password then
        return false, "Username and password are required"
    end

    local success, err = pcall(function()
        self.db:insert('clients', { username = username, password = password, traffic = traffic, expire = expire })
    end)
    if not success then
        print("Failed to create user in DB: " .. err)
        return false, "Failed to create user in DB"
    end

    local file = "/etc/ppp/chap-secrets"
    local entry_l2tp = string.format("%s\tl2tpd\t%s\t*", username, password)
    local entry_pptp = string.format("%s\tpptpd\t%s\t*", username, password)
    local ok, eerr = pcall(function()
        local f = io.open(file, "a")
        if not f then error("Cannot open " .. file) end
        f:write(entry_l2tp .. "\n")
        f:write(entry_pptp .. "\n")
        f:close()
    end)
    if not ok then
        print("Failed to add user to chap-secrets: " .. eerr)
        return false, "Failed to add user to chap-secrets"
    end
    self:_reloadVPN()
    return true, "User created successfully for DB, PPTP, and L2TP"
end

function CandyPanel:editUser(username, new_password, new_traffic, new_expire)
    if not username then
        return false, "Username is required"
    end
    
    local user = self.db:get('clients', { username = username })
    if not user then
        return false, "User not found"
    end
    
    local success, err = pcall(function()
        self.db:query("UPDATE clients SET password = ?, traffic = ?, expire = ? WHERE username = ?",
            { new_password, new_traffic, new_expire, username })
        
        local file = "/etc/ppp/chap-secrets"
        local ok, eerr = pcall(function()
            local f = io.open(file, "r")
            if not f then error("Cannot open " .. file) end
            local lines = {}
            for line in f:lines() do
                if not line:match("^" .. username .. "\t") then
                    table.insert(lines, line)
                end
            end
            f:close()
            
            table.insert(lines, string.format("%s\tl2tpd\t%s\t*", username, new_password))
            table.insert(lines, string.format("%s\tpptpd\t%s\t*", username, new_password))
            
            f = io.open(file, "w")
            if f then
                for _, line in ipairs(lines) do
                    f:write(line .. "\n")
                end
                f:close()
            end
        end)
        if not ok then
            error("Failed to edit user in chap-secrets: " .. eerr)
        end
    end)
    
    if not success then
        print("Failed to edit user: " .. err)
        return false, "Failed to edit user"
    end
    
    self:_reloadVPN()
    return true, "User edited successfully for DB, PPTP, and L2TP"
end

function CandyPanel:deleteUser(username)
    if not username then
        return false, "Username is required"
    end
    local success, err = pcall(function()
        self.db:query("DELETE FROM clients WHERE username = ?", { username })
        local file = "/etc/ppp/chap-secrets"
        local ok, eerr = pcall(function()
            local f = io.open(file, "r")
            if not f then error("Cannot open " .. file) end
            local lines = {}
            for line in f:lines() do
                if not line:match("^" .. username .. "\t") then
                    table.insert(lines, line)
                end
            end
            f:close()
            f = io.open(file, "w")
            if f then
                for _, line in ipairs(lines) do
                    f:write(line .. "\n")
                end
                f:close()
            end
        end)
        if not ok then
            print("Failed to delete user from chap-secrets: " .. eerr)
            return false, "Failed to delete user from chap-secrets"
        end
    end)
    if not success then
        print("Failed to delete user: " .. err)
        return false, "Failed to delete user"
    end
    self:_reloadVPN()
    return true, "User deleted successfully from DB, PPTP, and L2TP"
end

function CandyPanel:sync()
    local users = self.db:query("SELECT * FROM clients")
    for _, user in ipairs(users) do
        self:_mapPPPs()
        local iface_traffic = self:updateTraffic() or {}
        local iface = user.ppp_iface
        if iface and iface_traffic[iface] then
            local total = (iface_traffic[iface].rx + iface_traffic[iface].tx) / (1024 * 1024)
            self.db:query("UPDATE clients SET traffic = ? WHERE username = ?", { total, user.username })
        end
        if user.expire and os.time() > user.expire then
            self:deleteUser(user.username)
        end
    end
    return true, "All users synchronized successfully"
end

return { CandyPanel = CandyPanel }
