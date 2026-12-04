rom.log.info("TartarusHelloMod active in " .. _PLUGIN.guid)

local logged_import = false
rom.on_import.post(function(name)
    if not logged_import then
        logged_import = true
        rom.log.info("TartarusHelloMod observed post-import: " .. tostring(name))
    end
end)
