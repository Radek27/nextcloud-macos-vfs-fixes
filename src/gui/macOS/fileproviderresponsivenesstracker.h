/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QHash>
#include <QSet>
#include <QString>

namespace OCC::Mac
{

/**
 * @brief Decides when a File Provider extension that does not answer is reported to the user.
 *
 * A single missed ping is common: the extension may be busy (many downloads) or just being replaced by
 * fileproviderd. Only several failed checks in a row are reported, and the report is withdrawn as soon as
 * the extension answers again.
 */
class FileProviderResponsivenessTracker
{
public:
    //! The app checks an unreachable extension again only every five minutes, so two checks cover about five minutes.
    static constexpr auto failedChecksBeforeReport = 2;

    enum class Change {
        None,
        BecameUnresponsive, //!< Report now: the extension has not answered for `failedChecksBeforeReport` checks.
        BecameResponsive, //!< Withdraw the report: the extension answered again.
    };

    Change recordCheck(const QString &domainIdentifier, bool answered);
    [[nodiscard]] bool isReportedUnresponsive(const QString &domainIdentifier) const;
    //! Drop the state of a domain that was removed or replaced; nothing needs to be withdrawn for it.
    void forget(const QString &domainIdentifier);

private:
    QHash<QString, int> _failedChecks;
    QSet<QString> _reported;
};

} // namespace OCC::Mac
