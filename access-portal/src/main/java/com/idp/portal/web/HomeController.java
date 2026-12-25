package com.idp.portal.web;

import java.util.List;
import java.util.Set;
import java.util.stream.Collectors;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.security.oauth2.core.oidc.user.OidcUser;
import org.springframework.stereotype.Controller;
import org.springframework.ui.Model;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.servlet.mvc.support.RedirectAttributes;

import com.idp.portal.aws.AwsRole;
import com.idp.portal.aws.AwsRoleCatalog;
import com.idp.portal.config.PortalProperties;
import com.idp.portal.request.AccessRequest;
import com.idp.portal.request.AccessRequestService;
import com.idp.portal.request.RequestStatus;

@Controller
public class HomeController {

    private static final Logger log = LoggerFactory.getLogger(HomeController.class);

    private final AccessRequestService requests;
    private final AwsRoleCatalog catalog;
    private final PortalProperties props;

    public HomeController(AccessRequestService requests, AwsRoleCatalog catalog, PortalProperties props) {
        this.requests = requests;
        this.catalog = catalog;
        this.props = props;
    }

    @GetMapping("/")
    public String home(@AuthenticationPrincipal OidcUser user, Model model) {
        List<AccessRequest> mine = requests.requestsOf(user.getSubject());
        List<AccessRequest> approved = mine.stream().filter(r -> r.getStatus() == RequestStatus.APPROVED).toList();

        // Roles already approved or pending are left out of the dropdown.
        Set<String> taken = mine.stream()
            .filter(r -> r.getStatus() == RequestStatus.PENDING || r.getStatus() == RequestStatus.APPROVED)
            .map(AccessRequest::getRoleArn)
            .collect(Collectors.toSet());
        List<AwsRole> available = List.of();
        try {
            available = catalog.requestableRoles().stream().filter(r -> !taken.contains(r.arn())).toList();
        } catch (Exception e) {
            log.error("Could not list IAM roles", e);
            model.addAttribute("error", "Could not load AWS roles: " + e.getMessage());
        }

        model.addAttribute("user", user);
        model.addAttribute("approved", approved);
        model.addAttribute("requests", mine);
        model.addAttribute("availableRoles", available);
        model.addAttribute("awsLoginUrl", props.keycloak().awsLoginUrl());
        return "index";
    }

    @PostMapping("/requests")
    public String submit(@AuthenticationPrincipal OidcUser user,
                         @RequestParam String roleArn,
                         @RequestParam(required = false, defaultValue = "") String justification,
                         RedirectAttributes flash) {
        try {
            if (justification.isBlank()) {
                throw new IllegalArgumentException("Please give a reason for the request.");
            }
            AccessRequest r = requests.submit(user.getSubject(), user.getPreferredUsername(), user.getEmail(),
                roleArn, justification.strip());
            flash.addFlashAttribute("message", "Requested " + r.getRoleName() + ". An admin will review it.");
        } catch (RuntimeException e) {
            flash.addFlashAttribute("error", e.getMessage());
        }
        return "redirect:/";
    }

    @PostMapping("/requests/{id}/cancel")
    public String cancel(@AuthenticationPrincipal OidcUser user, @PathVariable long id, RedirectAttributes flash) {
        try {
            requests.cancel(id, user.getSubject());
            flash.addFlashAttribute("message", "Request cancelled.");
        } catch (RuntimeException e) {
            flash.addFlashAttribute("error", e.getMessage());
        }
        return "redirect:/";
    }
}
