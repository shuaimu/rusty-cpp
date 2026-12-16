// A line comment.
/* A block comment /* with a nested one */ still a comment */
fn main() {
    let x = 1; // trailing
    /* println!("{}", 99); */
    println!("{}", x /* inside */ + 1);
    /*
     * /* nested */ println!("{}", 98);
     */
}
