Pod::Spec.new do |s|
  s.name = "MapConductorGeoPackage"
  s.version = "1.5.0"
  s.summary = "MapConductor's GeoPackage reader and raster layer."
  s.license = { :type => "Apache-2.0", :file => "LICENSE" }
  s.author = "MapConductor"
  s.homepage = "https://github.com/MapConductor/ios-geopackage"
  s.source = { :git => "https://github.com/MapConductor/ios-geopackage.git", :tag => s.version.to_s }
  s.platform = :ios, "15.1"
  s.swift_version = "5.9"
  s.source_files = "Sources/MapConductorGeoPackage/**/*.swift"
  s.libraries = "z"
  s.dependency "MapConductorCore", "~> 1.5"
  s.dependency "MapConductorPMTiles", "~> 1.5"
end
