# rm -f Oral-B-iO.tapp; zip -j -0 Oral-B-iO.tapp manifest.json src/*

do                          # embed in `do` so we don't add anything to global namespace
  import introspect
  var oralb = introspect.module('OralB', true)     # load module but don't cache
  tasmota.add_extension(oralb)
end
