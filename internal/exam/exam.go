// Package exam is the registry of the certification exams sevzero has
// practice material for: the six CNCF Kubestronaut exams and the Linux
// Foundation Certified System Administrator (LFCS) exam, their domains, and
// the weight each domain carries. Scenarios and quiz questions point at a
// domain with a reference such as ckne/service-networking-and-dns or
// lfcs/operations-deployment; the scorecard (sev exam) weighs results by the
// same table.
//
// Kubestronaut domains, weights and competencies are transcribed from the
// curricula CNCF publishes at https://github.com/cncf/curriculum. LFCS
// domains and competencies follow the Linux Foundation LFCS exam blueprint.
// When a curriculum changes, this file changes with it and Revision says
// which one it follows.
package exam

import (
	"fmt"
	"regexp"
	"strings"
)

// Formats.
const (
	FormatHandsOn        = "hands-on"
	FormatMultipleChoice = "multiple-choice"
)

// Domain is one weighted section of a curriculum.
type Domain struct {
	// Slug is the name in lowercase with dashes; it is what references use.
	Slug string
	// Name is the heading as the curriculum prints it.
	Name string
	// Weight is the share of the exam in percent.
	Weight int
	// Competencies are the bullets under the heading, verbatim.
	Competencies []string
}

// Exam is one certification.
type Exam struct {
	ID       string
	Name     string
	Format   string
	Minutes  int
	Revision string // the curriculum file this follows
	// PassMark is the score in percent that the Linux Foundation's FAQ says
	// must be earned to pass, or 0 where its FAQ for the exam states none.
	// The curricula do not carry it; it follows
	// https://docs.linuxfoundation.org/tc-docs/certification (the FAQ for
	// CKA, CKAD and CKS, and the one for multiple-choice exams). A mock
	// sitting prints it next to its score, for orientation only.
	PassMark int
	// Questions is how many questions a multiple-choice exam asks (the
	// "Important Instructions" page for multiple-choice exams); 0 for a
	// hands-on exam.
	Questions int
	Domains   []Domain
}

// Domain returns the domain with the given slug.
func (e *Exam) Domain(slug string) (*Domain, bool) {
	for i := range e.Domains {
		if e.Domains[i].Slug == slug {
			return &e.Domains[i], true
		}
	}
	return nil, false
}

// RefPattern is the shape of a domain reference: exam/domain-slug.
var RefPattern = regexp.MustCompile(`^[a-z]+/[a-z0-9]+(-[a-z0-9]+)*$`)

// SplitRef splits and verifies a reference such as cka/storage.
func SplitRef(ref string) (*Exam, *Domain, error) {
	if !RefPattern.MatchString(ref) {
		return nil, nil, fmt.Errorf("exam reference %q must look like exam/domain, for example cka/storage", ref)
	}
	i := strings.IndexByte(ref, '/')
	e, ok := Lookup(ref[:i])
	if !ok {
		return nil, nil, fmt.Errorf("exam reference %q: unknown exam %q (known: %s)", ref, ref[:i], strings.Join(IDs(), ", "))
	}
	d, ok := e.Domain(ref[i+1:])
	if !ok {
		slugs := make([]string, len(e.Domains))
		for j, dom := range e.Domains {
			slugs[j] = dom.Slug
		}
		return nil, nil, fmt.Errorf("exam reference %q: %s has no domain %q (known: %s)", ref, e.ID, ref[i+1:], strings.Join(slugs, ", "))
	}
	return e, d, nil
}

// Lookup returns the exam with the given id, case-insensitively.
func Lookup(id string) (*Exam, bool) {
	id = strings.ToLower(strings.TrimSpace(id))
	for i := range exams {
		if exams[i].ID == id {
			return &exams[i], true
		}
	}
	return nil, false
}

// All returns every exam in order: the six Kubestronaut exams (two
// multiple-choice associate exams, then four hands-on exams) followed by
// the Linux Foundation LFCS exam.
func All() []*Exam {
	out := make([]*Exam, len(exams))
	for i := range exams {
		out[i] = &exams[i]
	}
	return out
}

// IDs lists the exam ids in the same order as All.
func IDs() []string {
	out := make([]string, len(exams))
	for i := range exams {
		out[i] = exams[i].ID
	}
	return out
}

var exams = []Exam{
	{
		ID: "kcna", Name: "Kubernetes and Cloud Native Associate", Format: FormatMultipleChoice, Minutes: 90, PassMark: 75, Questions: 60,
		Revision: "KCNA_Curriculum.pdf",
		Domains: []Domain{
			{Slug: "kubernetes-fundamentals", Name: "Kubernetes Fundamentals", Weight: 44, Competencies: []string{
				"Kubernetes Core Concepts", "Administration", "Scheduling", "Containerization",
			}},
			{Slug: "container-orchestration", Name: "Container Orchestration", Weight: 28, Competencies: []string{
				"Networking", "Security", "Troubleshooting", "Storage",
			}},
			{Slug: "cloud-native-application-delivery", Name: "Cloud Native Application Delivery", Weight: 16, Competencies: []string{
				"Application Delivery", "Debugging",
			}},
			{Slug: "cloud-native-architecture", Name: "Cloud Native Architecture", Weight: 12, Competencies: []string{
				"Observability", "Cloud Native Ecosystem and Principles", "Cloud Native Community and Collaboration",
			}},
		},
	},
	{
		ID: "kcsa", Name: "Kubernetes and Cloud Native Security Associate", Format: FormatMultipleChoice, Minutes: 90, PassMark: 75, Questions: 60,
		Revision: "KCSA Curriculum.pdf",
		Domains: []Domain{
			{Slug: "overview-of-cloud-native-security", Name: "Overview of Cloud Native Security", Weight: 14, Competencies: []string{
				"The 4Cs of Cloud Native Security", "Cloud Provider and Infrastructure Security", "Controls and Frameworks",
				"Isolation Techniques", "Artifact Repository and Image Security", "Workload and Application Code Security",
			}},
			{Slug: "kubernetes-cluster-component-security", Name: "Kubernetes Cluster Component Security", Weight: 22, Competencies: []string{
				"API Server", "Controller Manager", "Scheduler", "Kubelet", "Container Runtime", "KubeProxy", "Pod", "Etcd",
				"Container Networking", "Client Security", "Storage",
			}},
			{Slug: "kubernetes-security-fundamentals", Name: "Kubernetes Security Fundamentals", Weight: 22, Competencies: []string{
				"Pod Security Standards", "Pod Security Admissions", "Authentication", "Secrets", "Isolation and Segmentation",
				"Audit Logging", "Network Policy",
			}},
			{Slug: "kubernetes-threat-model", Name: "Kubernetes Threat Model", Weight: 16, Competencies: []string{
				"Kubernetes Trust Boundaries and Data Flow", "Persistence", "Denial of Service",
				"Malicious Code Execution and Compromised Applications in Containers", "Attacker on the Network",
				"Access to Sensitive Data", "Privilege Escalation",
			}},
			{Slug: "platform-security", Name: "Platform Security", Weight: 16, Competencies: []string{
				"Supply Chain Security", "Image Repository", "Observability", "Service Mesh", "PKI", "Connectivity", "Admission Control",
			}},
			{Slug: "compliance-and-security-frameworks", Name: "Compliance and Security Frameworks", Weight: 10, Competencies: []string{
				"Compliance Frameworks", "Threat Modeling Frameworks", "Supply Chain Compliance", "Automation and Tooling",
			}},
		},
	},
	{
		ID: "cka", Name: "Certified Kubernetes Administrator", Format: FormatHandsOn, Minutes: 120, PassMark: 66,
		Revision: "CKA_Curriculum_v1.37.pdf",
		Domains: []Domain{
			{Slug: "cluster-architecture-installation-and-configuration", Name: "Cluster Architecture, Installation and Configuration", Weight: 25, Competencies: []string{
				"Manage role based access control (RBAC)",
				"Prepare underlying infrastructure for installing a Kubernetes cluster",
				"Create and manage Kubernetes clusters using kubeadm",
				"Manage the lifecycle of Kubernetes clusters",
				"Implement and configure a highly-available control plane",
				"Use Helm and Kustomize to install cluster components",
				"Understand extension interfaces (CNI, CSI, CRI, etc.)",
				"Understand CRDs, install and configure operators",
			}},
			{Slug: "workloads-and-scheduling", Name: "Workloads and Scheduling", Weight: 15, Competencies: []string{
				"Understand application deployments and how to perform rolling update and rollbacks",
				"Use ConfigMaps and Secrets to configure applications",
				"Configure workload autoscaling",
				"Understand the primitives used to create robust, self-healing, application deployments",
				"Configure Pod admission and scheduling (limits, node affinity, etc.)",
			}},
			{Slug: "servicing-and-networking", Name: "Servicing and Networking", Weight: 20, Competencies: []string{
				"Understand connectivity between Pods",
				"Define and enforce Network Policies",
				"Use ClusterIP, NodePort, LoadBalancer service types and endpoints",
				"Use the Gateway API to manage Ingress traffic",
				"Know how to use Ingress controllers and Ingress resources",
				"Understand and use CoreDNS",
			}},
			{Slug: "storage", Name: "Storage", Weight: 10, Competencies: []string{
				"Implement storage classes and dynamic volume provisioning",
				"Configure volume types, access modes and reclaim policies",
				"Manage persistent volumes and persistent volume claims",
			}},
			{Slug: "troubleshooting", Name: "Troubleshooting", Weight: 30, Competencies: []string{
				"Troubleshoot clusters and nodes",
				"Troubleshoot cluster components",
				"Monitor cluster and application resource usage",
				"Manage and evaluate container output streams",
				"Troubleshoot services and networking",
			}},
		},
	},
	{
		ID: "ckad", Name: "Certified Kubernetes Application Developer", Format: FormatHandsOn, Minutes: 120, PassMark: 66,
		Revision: "CKAD_Curriculum_v1.37.pdf",
		Domains: []Domain{
			{Slug: "application-design-and-build", Name: "Application Design and Build", Weight: 20, Competencies: []string{
				"Define, build and modify container images",
				"Choose and use the right workload resource (Deployment, DaemonSet, CronJob, etc.)",
				"Understand multi-container Pod design patterns (e.g. sidecar, init and others)",
				"Utilize persistent and ephemeral volumes",
			}},
			{Slug: "application-deployment", Name: "Application Deployment", Weight: 20, Competencies: []string{
				"Use Kubernetes primitives to implement common deployment strategies (e.g. blue/green or canary)",
				"Understand Deployments and how to perform rolling updates",
				"Use the Helm package manager to deploy existing packages",
				"Kustomize",
			}},
			{Slug: "application-observability-and-maintenance", Name: "Application Observability and Maintenance", Weight: 15, Competencies: []string{
				"Understand API depreciations",
				"Implement probes and health checks",
				"Use built-in CLI tools to monitor Kubernetes applications",
				"Utilize container logs",
				"Debugging in Kubernetes",
			}},
			{Slug: "application-environment-configuration-and-security", Name: "Application Environment, Configuration and Security", Weight: 25, Competencies: []string{
				"Discover and use resources that extend Kubernetes (CRD, Operators)",
				"Understand authentication, authorization and admission control",
				"Understand requests, limits, quotas",
				"Define resource requirements",
				"Understand ConfigMaps",
				"Create & consume Secrets",
				"Understand ServiceAccounts",
				"Understand Application Security (SecurityContexts, Capabilities, etc.)",
			}},
			{Slug: "services-and-networking", Name: "Services and Networking", Weight: 20, Competencies: []string{
				"Demonstrate basic understanding of NetworkPolicies",
				"Provide and troubleshoot access to applications via services",
				"Use Ingress rules to expose applications",
			}},
		},
	},
	{
		ID: "cks", Name: "Certified Kubernetes Security Specialist", Format: FormatHandsOn, Minutes: 120, PassMark: 67,
		Revision: "CKS_Curriculum v1.37.pdf",
		Domains: []Domain{
			{Slug: "cluster-setup", Name: "Cluster Setup", Weight: 15, Competencies: []string{
				"Use Network security policies to restrict cluster level access",
				"Use CIS benchmark to review the security configuration of Kubernetes components (etcd, kubelet, kubedns, kubeapi)",
				"Properly set up Ingress objects with TLS",
				"Protect node metadata and endpoints",
				"Verify platform binaries before deploying",
			}},
			{Slug: "cluster-hardening", Name: "Cluster Hardening", Weight: 15, Competencies: []string{
				"Use Role Based Access Controls to minimize exposure",
				"Exercise caution in using service accounts e.g. disable defaults, minimize permissions on newly created ones",
				"Restrict access to Kubernetes API",
				"Upgrade Kubernetes to avoid vulnerabilities",
			}},
			{Slug: "system-hardening", Name: "System Hardening", Weight: 10, Competencies: []string{
				"Minimize host OS footprint (reduce attack surface)",
				"Using least-privilege identity and access management",
				"Minimize external access to the network",
				"Appropriately use kernel hardening tools such as AppArmor, seccomp",
			}},
			{Slug: "minimize-microservice-vulnerabilities", Name: "Minimize Microservice Vulnerabilities", Weight: 20, Competencies: []string{
				"Use appropriate pod security standards",
				"Manage kubernetes secrets",
				"Understand and implement isolation techniques (multi-tenancy, sandboxed containers, etc.)",
				"Implement Pod-to-Pod encryption (Cilium, Istio)",
			}},
			{Slug: "supply-chain-security", Name: "Supply Chain Security", Weight: 20, Competencies: []string{
				"Minimize base image footprint",
				"Understand your supply chain (e.g. SBOM, CI/CD, artifact repositories)",
				"Secure your supply chain (permitted registries, sign and validate artifacts, etc.)",
				"Perform static analysis of user workloads and container images (e.g. Kubesec, KubeLinter)",
			}},
			{Slug: "monitoring-logging-and-runtime-security", Name: "Monitoring, Logging and Runtime Security", Weight: 20, Competencies: []string{
				"Perform behavioral analytics to detect malicious activities",
				"Detect threats within physical infrastructure, apps, networks, data, users and workloads",
				"Investigate and identify phases of attack and bad actors within the environment",
				"Ensure immutability of containers at runtime",
				"Use Kubernetes audit logs to monitor access",
			}},
		},
	},
	{
		ID: "ckne", Name: "Certified Kubernetes Network Engineer", Format: FormatHandsOn, Minutes: 120,
		Revision: "CKNE_Curriculum.pdf",
		Domains: []Domain{
			{Slug: "core-infrastructure-and-cni", Name: "Core Infrastructure and CNI", Weight: 15, Competencies: []string{
				"Installing and Configuring CNI Plugins",
				"Managing IPAM and Pod CIDR Allocation",
				"Using Linux Tools (iptables, ip, tcpdump) for Packet-level Issues",
				"Troubleshooting Pod Connectivity (DNS, pod-to-pod)",
				"Configuring Multi-interface Pods",
			}},
			{Slug: "service-networking-and-dns", Name: "Service Networking and DNS", Weight: 25, Competencies: []string{
				"Configuring L4 Services",
				"Understanding kube-proxy and CNI Alternatives",
				"Customizing coreDNS for Services",
				"Troubleshooting Service Network Traffic",
				"Configuring Pod Endpoint Availability",
				"Managing Traffic with the Gateway API (Gateway, HTTPRoutes)",
			}},
			{Slug: "advanced-traffic-management", Name: "Advanced Traffic Management", Weight: 20, Competencies: []string{
				"Optimizing LLM Traffic",
				"Implementing Routing to Expose Networks",
				"Configuring Egress Gateways for Cluster Exit Traffic",
				"Implementing Cross Cluster Service Discovery and Load Balancing",
			}},
			{Slug: "network-security-and-policy", Name: "Network Security and Policy", Weight: 25, Competencies: []string{
				"Securing Traffic with Network Policies",
				"Implementing Node and Pod Level Encryption",
				"Managing TLS Certificates for Gateway API",
				"Implementing Pod-level Authentication and Authorization",
			}},
			{Slug: "observability", Name: "Observability", Weight: 15, Competencies: []string{
				"Analyzing Network Health Using Metrics",
				"Troubleshooting End-to-End Network Performance with Tracing",
				"Auditing Traffic with Logs",
			}},
		},
	},
	{
		ID: "lfcs", Name: "Linux Foundation Certified System Administrator", Format: FormatHandsOn, Minutes: 120, PassMark: 67,
		Revision: "LFCS Domains & Competencies",
		Domains: []Domain{
			{Slug: "operations-deployment", Name: "Operations Deployment", Weight: 25, Competencies: []string{
				"Configure kernel parameters, persistent and non-persistent",
				"Diagnose, identify, manage, and troubleshoot processes and services",
				"Manage or schedule jobs for executing commands",
				"Search for, install, validate, and maintain software packages or repositories",
				"Recover from hardware, operating system, or filesystem failures",
				"Manage Virtual Machines (libvirt)",
				"Configure container engines, create and manage containers",
				"Create and enforce Mandatory Access Control using SELinux",
			}},
			{Slug: "networking", Name: "Networking", Weight: 25, Competencies: []string{
				"Configure networking and hostname resolution statically or dynamically",
				"Configure IPv4 and IPv6 networking and routing",
				"Configure network services, load balancers, and reverse proxies",
				"Configure packet filtering, port redirection, and network address translation",
				"Configure SSH servers and clients",
				"Synchronize time using other network peers",
				"Configure bridges and bonding interfaces",
			}},
			{Slug: "storage", Name: "Storage", Weight: 20, Competencies: []string{
				"List, create, delete, modify, and mount storage partitions and filesystems",
				"Configure and manage swap space",
				"Configure and manage Logical Volume Manager (LVM) storage",
				"Configure systems to mount filesystems at or during boot",
				"Configure and manage remote filesystems and automounters",
				"Manage and troubleshoot disk space and filesystem usage",
			}},
			{Slug: "essential-commands", Name: "Essential Commands", Weight: 20, Competencies: []string{
				"Log into local and remote graphical and text mode consoles",
				"Search for files, compare and manipulate file content, and manage archives and compression",
				"Create, delete, copy, and move files, directories, and links",
				"Use input-output redirection and regular expressions to analyze text",
				"Perform basic Git operations",
				"Monitor and troubleshoot system performance, resource constraints, and SSL/TLS certificates",
			}},
			{Slug: "users-and-groups", Name: "Users and Groups", Weight: 10, Competencies: []string{
				"Create, delete, and modify local user accounts and groups",
				"Manage personal and system-wide environment profiles",
				"Configure user resource limits and privilege delegation (sudo)",
				"Manage file permissions, ownership, and Access Control Lists (ACLs)",
				"Configure the system to use LDAP user and group information",
			}},
		},
	},
}
