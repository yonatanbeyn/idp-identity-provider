package com.idp.portal.web;

import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.security.oauth2.core.oidc.user.OidcUser;
import org.springframework.stereotype.Controller;
import org.springframework.ui.Model;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.servlet.mvc.support.RedirectAttributes;

import com.idp.portal.aws.AwsRoleCatalog;
import com.idp.portal.request.AccessRequestService;
import com.idp.portal.request.RequestStatus;

/** Restricted to the portal-admin realm role in SecurityConfig. */
@Controller
@RequestMapping("/admin")
public class AdminController {

    private final AccessRequestService requests;
    private final AwsRoleCatalog catalog;

    public AdminController(AccessRequestService requests, AwsRoleCatalog catalog) {
        this.requests = requests;
        this.catalog = catalog;
    }

    @GetMapping
    public String dashboard(@AuthenticationPrincipal OidcUser user, Model model) {
        model.addAttribute("user", user);
        model.addAttribute("pending", requests.withStatus(RequestStatus.PENDING));
        model.addAttribute("approved", requests.withStatus(RequestStatus.APPROVED));
        model.addAttribute("history", requests.recentDecisions());
        try {
            model.addAttribute("roles", catalog.requestableRoles());
            model.addAttribute("providerArn", catalog.providerArn());
        } catch (Exception e) {
            model.addAttribute("error", "Could not load AWS roles: " + e.getMessage());
        }
        return "admin";
    }

    @PostMapping("/requests/{id}/approve")
    public String approve(@AuthenticationPrincipal OidcUser admin, @PathVariable long id,
                          @RequestParam(required = false) String note, RedirectAttributes flash) {
        return act(flash, "Request #" + id + " approved.",
            () -> requests.approve(id, admin.getPreferredUsername(), note));
    }

    @PostMapping("/requests/{id}/reject")
    public String reject(@AuthenticationPrincipal OidcUser admin, @PathVariable long id,
                         @RequestParam(required = false) String note, RedirectAttributes flash) {
        return act(flash, "Request #" + id + " rejected.",
            () -> requests.reject(id, admin.getPreferredUsername(), note));
    }

    @PostMapping("/requests/{id}/revoke")
    public String revoke(@AuthenticationPrincipal OidcUser admin, @PathVariable long id,
                         @RequestParam(required = false) String note, RedirectAttributes flash) {
        return act(flash, "Access from request #" + id + " revoked.",
            () -> requests.revoke(id, admin.getPreferredUsername(), note));
    }

    @PostMapping("/roles/refresh")
    public String refreshRoles(RedirectAttributes flash) {
        catalog.refresh();
        flash.addFlashAttribute("message", "Role list refreshed from AWS.");
        return "redirect:/admin";
    }

    private String act(RedirectAttributes flash, String success, Runnable action) {
        try {
            action.run();
            flash.addFlashAttribute("message", success);
        } catch (RuntimeException e) {
            flash.addFlashAttribute("error", e.getMessage());
        }
        return "redirect:/admin";
    }
}
