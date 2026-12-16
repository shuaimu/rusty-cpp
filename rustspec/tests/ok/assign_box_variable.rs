struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

// Replacing a whole box drops the old box and its content.
fn main() {
    let mut b = Box::new(D { id: 1 });
    b = Box::new(D { id: 2 });
    println!("{}", 0);
}
