import CoreImage
import Foundation

public enum RemotePairing {
	public static let version = 1

	public static func uri(host: String, port: UInt16, token: String, name: String) -> String {
		var components = URLComponents()
		components.scheme = "bol"
		components.host = "pair"
		components.queryItems = [
			URLQueryItem(name: "v", value: String(version)), URLQueryItem(name: "host", value: host),
			URLQueryItem(name: "port", value: String(port)), URLQueryItem(name: "token", value: token),
			URLQueryItem(name: "name", value: name),
		]
		return components.string ?? ""
	}

	public static func qrImage(text: String, scale: CGFloat = 8) -> CGImage? {
		guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
		filter.setValue(Data(text.utf8), forKey: "inputMessage")
		filter.setValue("M", forKey: "inputCorrectionLevel")
		guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) else {
			return nil
		}
		return CIContext().createCGImage(output, from: output.extent)
	}
}
