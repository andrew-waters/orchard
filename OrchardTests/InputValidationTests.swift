import Testing
import Foundation
@testable import Orchard

// Pure validators extracted from the Add DNS / Add Network forms.

@Test("Domain validation: well-formed domains pass")
func domainValid() {
    for d in ["example.com", "a.b.c", "test", "my-app.local", "sub.domain.example.com"] {
        #expect(InputValidation.isValidDomainName(d), "\(d) should be valid")
    }
}

@Test("Domain validation: malformed domains are rejected")
func domainInvalid() {
    for d in ["", "-foo.com", "foo-.com", "foo..bar", "café.com", "foo/bar"] {
        #expect(!InputValidation.isValidDomainName(d), "\(d) should be rejected")
    }
}

@Test("Network-name validation: single alphanumeric labels pass, others fail")
func networkName() {
    for ok in ["bridge", "my-net", "net1", "a"] {
        #expect(InputValidation.isValidNetworkName(ok), "\(ok) should be valid")
    }
    for bad in ["", "-net", "net-", "my_net", "a b", "with.dot"] {
        #expect(!InputValidation.isValidNetworkName(bad), "\(bad) should be rejected")
    }
}

@Test("Subnet validation: dotted-quad + /prefix passes, missing/oversized prefix fails")
func subnet() {
    for ok in ["10.0.0.0/24", "192.168.1.0/16", "0.0.0.0/0", "172.16.0.0/32"] {
        #expect(InputValidation.isValidSubnet(ok), "\(ok) should be valid")
    }
    for bad in ["10.0.0.0", "10.0.0.0/33", "foo/24", "10.0.0/24", "",
                "999.999.999.999/24", "256.0.0.0/24"] {
        #expect(!InputValidation.isValidSubnet(bad), "\(bad) should be rejected")
    }
}

@Test("Network subnet validation: enforces /30 or larger and RFC 1918 private ranges")
func networkSubnetRules() {
    // Valid private subnets across all three RFC 1918 ranges, including the /30 boundary.
    for ok in ["10.0.0.0/8", "10.1.2.0/24", "172.16.0.0/12", "172.31.255.252/30", "192.168.1.0/24", "192.168.1.0/30"] {
        #expect(InputValidation.networkSubnetError(ok) == nil, "\(ok) should be accepted")
    }

    // Too small (/31 and /32) reports the size rule.
    for small in ["192.168.1.0/31", "10.0.0.1/32"] {
        let error = InputValidation.networkSubnetError(small)
        #expect(error != nil, "\(small) should be rejected")
        #expect(error?.contains("/30") == true)
    }

    // Public / non-private ranges report the private range rule.
    for publicRange in ["8.8.8.0/24", "172.32.0.0/16", "192.169.0.0/24", "0.0.0.0/0"] {
        let error = InputValidation.networkSubnetError(publicRange)
        #expect(error != nil, "\(publicRange) should be rejected")
        #expect(error?.contains("10.0.0.0/8") == true)
    }
}

@Test("Image-reference validation: lowercase repositories with an optional registry and tag")
func imageReference() {
    for ok in ["web", "web:latest", "myapp:V1.2_rc-1", "localhost:5000/myapp:v1", "ghcr.io/me/app", "a/b/c:d"] {
        #expect(InputValidation.isValidImageReference(ok), "\(ok) should be valid")
    }
    for bad in ["", "Web:latest", "web:", ":latest", "web latest", "-web", "web:tag/x"] {
        #expect(!InputValidation.isValidImageReference(bad), "\(bad) should be rejected")
    }
}
