import Foundation

enum AdBlockRules {
    static let jsonString: String = """
    [
      {
        "trigger": {
          "url-filter": ".*",
          "if-domain": [
            "*doubleclick.net",
            "*googlesyndication.com",
            "*googleadservices.com",
            "*adnxs.com",
            "*adsrvr.org",
            "*popads.net",
            "*popcash.net",
            "*propellerads.com",
            "*exoclick.com",
            "*taboola.com",
            "*outbrain.com",
            "*mgid.com",
            "*adsterra.com",
            "*onclickads.net",
            "*trafficjunky.net",
            "*juicyads.com",
            "*amazon-adsystem.com",
            "*criteo.com"
          ]
        },
        "action": {
          "type": "block"
        }
      },
      {
        "trigger": {
          "url-filter": ".*(popup|popunder|banner_ad|adserver|pagead2).*",
          "resource-type": ["script", "popup", "document"]
        },
        "action": {
          "type": "block"
        }
      }
    ]
    """
}
