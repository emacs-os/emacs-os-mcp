# Reporting a security problem

Please report it privately: on GitHub, open this repository's
**Security** tab and choose **Report a vulnerability**. Do not open a
public issue for it.

What counts: anything that lets someone other than you, or a web page,
reach a server of yours; a sandboxed Emacs (a profile) reaching past
what the README says it can; the private mark or a password prompt
leaking text it is documented to hide; the token showing up anywhere
but its file.

What does not: a client you connected having total control of your
Emacs, and so of your user account. That is the point of this package;
see "What a sandbox does not give you" and "Private buffers" in the
README for what is and is not promised.
